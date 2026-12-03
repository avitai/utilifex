#!/usr/bin/env python3
r"""Purpose: select / drop / rename / filter / cast columns in a CSV stream.

Tags: csv, transform, text-processing, etl
Deps-Required:
Deps-Optional:
OS: both
Status: released

Streams a CSV through a chain of column-wise transformations:

  --select COL[,COL...]    Keep only these columns (in order).
  --drop COL[,COL...]      Drop these columns (after --select).
  --rename OLD=NEW         Rename. Repeatable.
  --cast COL=TYPE          Coerce a column. TYPE in {int, float, bool}.
                           Repeatable. Bad values become "" (empty);
                           the report counts them.
  --where COL=VALUE        Keep rows whose COL equals VALUE.
                           Operators: =, !=, =~ (regex), !~ (regex), <,
                           >, <=, >= (numeric). Repeatable; ANDed. A
                           numeric comparison is false for a cell that
                           is not a number.

--where and --cast name input columns, whatever --select, --drop and
--rename do. Every column an option names must be in the input's
header row, or the run exits 2 before reading any record.

Streams input to output (no full-load); safe for big files. A record
with more or fewer fields than the header is reported and left out;
the rest are written and the run exits 2. A file given to --output is
replaced only when the whole input was read without error.

The filter language is intentionally restricted (no Python eval). For
arbitrary-expression filtering, pipe through `awk`, `miller`, or `xan`.

Exit status: 0 done; 2 invalid options, an unreadable input, or a
record that could not be read.

Examples:
  csv-transform.py --select id,name,age --where 'age>=18' \
      --output adults.csv < users.csv
  csv-transform.py --rename name=full_name --cast age=int < users.csv
  csv-transform.py --where 'email=~@example\.com$' < users.csv
"""

from __future__ import annotations

import contextlib
import csv
import operator
import re
import sys
from collections.abc import Callable, Generator
from dataclasses import dataclass, field
from pathlib import Path
from typing import IO, Annotated, Final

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
from utilifex.conditions import split_condition
from utilifex.files import replace_on_success, utf8_stream
from utilifex.log import get_logger
from utilifex.report import Report

logger = get_logger(__name__)

app = build_app(
    name="csv-transform",
    category="text-processing",
    help_text="Select/drop/rename/filter/cast columns in a CSV stream.",
)

WHERE_OPS: Final[tuple[str, ...]] = ("=~", "!~", "!=", "<=", ">=", "<", ">", "=")
REGEX_OPS: Final[frozenset[str]] = frozenset({"=~", "!~"})
NUMERIC_OPS: Final[dict[str, Callable[[float, float], bool]]] = {
    "<": operator.lt,
    ">": operator.gt,
    "<=": operator.le,
    ">=": operator.ge,
}
TRUE_WORDS: Final[frozenset[str]] = frozenset({"true", "1", "yes", "y", "t"})
FALSE_WORDS: Final[frozenset[str]] = frozenset({"false", "0", "no", "n", "f"})


def _cast_int(raw: str) -> str | None:
    """An integer literal, or a decimal such as "25.7" truncated; None if neither."""
    try:
        return str(int(raw))
    except ValueError:
        pass
    try:
        return str(int(float(raw)))
    except (ValueError, OverflowError):
        return None


def _cast_float(raw: str) -> str | None:
    """A float, or None."""
    try:
        return str(float(raw))
    except ValueError:
        return None


def _cast_bool(raw: str) -> str | None:
    """Return "True" or "False" from the usual words, or None."""
    lower = raw.strip().lower()
    if lower in TRUE_WORDS:
        return "True"
    if lower in FALSE_WORDS:
        return "False"
    return None


CASTS: Final[dict[str, Callable[[str], str | None]]] = {
    "int": _cast_int,
    "float": _cast_float,
    "bool": _cast_bool,
}


@dataclass(frozen=True, slots=True)
class WhereClause:
    """One safe filter clause: COL OP VALUE, with its regex or number parsed once."""

    col: str
    op: str
    value: str
    pattern: re.Pattern[str] | None = None
    number: float | None = None

    def matches(self, row: dict[str, str]) -> bool:
        """True when the row's cell satisfies the clause."""
        cell = row[self.col]
        if self.pattern is not None:
            return (self.pattern.search(cell) is not None) == (self.op == "=~")
        if self.number is not None:
            try:
                return NUMERIC_OPS[self.op](float(cell), self.number)
            except ValueError:
                return False
        return (cell == self.value) == (self.op == "=")


def _parse_where(raw: str) -> WhereClause:
    """`COL OP VALUE` -> WhereClause; raise ValueError for anything that cannot run."""
    try:
        col, op, value = split_condition(raw, WHERE_OPS)
    except ValueError as e:
        msg = f"--where: {e}"
        raise ValueError(msg) from e
    if op in REGEX_OPS:
        try:
            return WhereClause(col, op, value, pattern=re.compile(value))
        except re.error as e:
            msg = f"--where {raw!r}: invalid regex: {e}"
            raise ValueError(msg) from e
    if op in NUMERIC_OPS:
        try:
            return WhereClause(col, op, value, number=float(value))
        except ValueError as e:
            msg = f"--where {raw!r}: {op} compares numbers, and {value!r} is not one"
            raise ValueError(msg) from e
    return WhereClause(col, op, value)


def _empty_str_list() -> list[str]:
    """Typed factory."""
    return []


def _empty_str_dict() -> dict[str, str]:
    """Typed factory."""
    return {}


def _empty_where_list() -> list[WhereClause]:
    """Typed factory."""
    return []


@dataclass(frozen=True, slots=True)
class Plan:
    """The set of transformations to apply, in order."""

    select: list[str] = field(default_factory=_empty_str_list)
    drop: list[str] = field(default_factory=_empty_str_list)
    rename: dict[str, str] = field(default_factory=_empty_str_dict)
    casts: dict[str, str] = field(default_factory=_empty_str_dict)
    wheres: list[WhereClause] = field(default_factory=_empty_where_list)


@dataclass(frozen=True, slots=True)
class Counts:
    """What one run read and wrote."""

    rows_in: int
    rows_out: int
    cast_failures: int
    bad_records: list[str]


def _split_csv_arg(raw: str | None) -> list[str]:
    """`--select a,b,c` -> ['a','b','c']."""
    if not raw:
        return []
    return [tok.strip() for tok in raw.split(",") if tok.strip()]


def _parse_kv_list(option: str, values: list[str]) -> dict[str, str]:
    """Each element is `key=val`, each key once."""
    out: dict[str, str] = {}
    for raw in values:
        key, sep, value = raw.partition("=")
        key, value = key.strip(), value.strip()
        if not sep or not key or not value:
            msg = f"{option}: expected KEY=VALUE, got: {raw!r}"
            raise ValueError(msg)
        if key in out:
            msg = f"{option}: {key!r} is given twice"
            raise ValueError(msg)
        out[key] = value
    return out


def _build_plan(
    select: str | None, drop: str | None, rename: list[str], cast: list[str], where: list[str]
) -> Plan:
    """Parse every option; raise ValueError naming the first that cannot be used."""
    casts = _parse_kv_list("--cast", cast)
    for col, kind in casts.items():
        if kind not in CASTS:
            msg = f"--cast {col}={kind}: TYPE must be one of {', '.join(CASTS)}"
            raise ValueError(msg)
    return Plan(
        select=_split_csv_arg(select),
        drop=_split_csv_arg(drop),
        rename=_parse_kv_list("--rename", rename),
        casts=casts,
        wheres=[_parse_where(w) for w in where],
    )


def _output_columns(plan: Plan, header: list[str]) -> list[str]:
    """The input columns to write, in order; raise ValueError for an unknown or repeated name."""
    if len(set(header)) != len(header):
        msg = f"the header row repeats a column name: {header}"
        raise ValueError(msg)
    named = {
        "--select": plan.select,
        "--drop": plan.drop,
        "--rename": list(plan.rename),
        "--cast": list(plan.casts),
        "--where": [w.col for w in plan.wheres],
    }
    for option, columns in named.items():
        unknown = [c for c in columns if c not in header]
        if unknown:
            msg = f"{option} references unknown column(s): {unknown}"
            raise ValueError(msg)
    columns = [c for c in (plan.select or header) if c not in plan.drop]
    renamed = [plan.rename.get(c, c) for c in columns]
    if len(set(renamed)) != len(renamed):
        msg = f"--rename gives two output columns one name: {renamed}"
        raise ValueError(msg)
    return columns


def _transform(in_fh: IO[str], out_fh: IO[str], plan: Plan) -> Counts:
    """Read the header and every record, write the kept rows, and return the counts."""
    reader = csv.reader(in_fh)
    header = next(reader, None)
    if header is None:
        msg = "the input has no header row"
        raise ValueError(msg)
    columns = _output_columns(plan, header)
    writer = csv.writer(out_fh)
    writer.writerow([plan.rename.get(c, c) for c in columns])
    rows_in = rows_out = cast_failures = 0
    bad: list[str] = []
    for record in reader:
        rows_in += 1
        if len(record) != len(header):
            bad.append(
                f"record {rows_in} (ending on line {reader.line_num}) has "
                f"{len(record)} fields, not {len(header)}"
            )
            continue
        row = dict(zip(header, record, strict=True))
        for col, kind in plan.casts.items():
            cast = CASTS[kind](row[col]) if row[col] else ""
            cast_failures += cast is None
            row[col] = cast or ""
        if all(w.matches(row) for w in plan.wheres):
            writer.writerow([row[c] for c in columns])
            rows_out += 1
    return Counts(rows_in, rows_out, cast_failures, bad)


@contextlib.contextmanager
def _output(path: Path | None) -> Generator[IO[str]]:
    """Yield stdout, or a file that replaces `path` only if the block succeeds."""
    if path is None:
        yield utf8_stream(sys.stdout)
        return
    with replace_on_success(path, newline="") as handle:
        yield handle


class BadRecordsError(ValueError):
    """Records that could not be read; the rest were transformed."""

    def __init__(self, counts: Counts) -> None:
        """Keep the counts of the run that met them."""
        super().__init__("; ".join(counts.bad_records))
        self.counts = counts


def _run_transform(plan: Plan, input_path: Path | None, output_path: Path | None) -> Counts:
    """Transform the input to the output; raise BadRecordsError, ValueError, OSError, csv.Error."""
    in_ctx = (
        input_path.open("r", encoding="utf-8", newline="")
        if input_path
        else contextlib.nullcontext(utf8_stream(sys.stdin, newline=""))
    )
    with in_ctx as in_fh, _output(output_path) as out_fh:
        counts = _transform(in_fh, out_fh, plan)
        if counts.bad_records:
            raise BadRecordsError(counts)
    return counts


def _record_counts(report: Report, counts: Counts) -> None:
    """Counts and the cast-failure warning."""
    report.set_count("rows_in", counts.rows_in)
    report.set_count("rows_out", counts.rows_out)
    report.set_count("cast_failures", counts.cast_failures)
    if counts.cast_failures:
        message = (
            f"--cast: {counts.cast_failures} value(s) could not be cast and were written empty"
        )
        logger.warning("%s", message)
        report.add_warning(message)


@app.callback(invoke_without_command=True)
def main(  # pyright: ignore[reportUnusedFunction] -- Typer registers it through the decorator
    ctx: typer.Context,
    select: Annotated[
        str | None,
        typer.Option("--select", help="Comma-separated columns to keep."),
    ] = None,
    drop: Annotated[
        str | None,
        typer.Option("--drop", help="Comma-separated columns to drop."),
    ] = None,
    rename: Annotated[
        list[str],
        typer.Option("--rename", help="Repeatable. OLD=NEW."),
    ] = [],  # noqa: B006 - typer treats this as the option default; never mutated
    cast: Annotated[
        list[str],
        typer.Option("--cast", help="Repeatable. COL=TYPE where TYPE in {int, float, bool}."),
    ] = [],  # noqa: B006 - typer treats this as the option default; never mutated
    where: Annotated[
        list[str],
        typer.Option(
            "--where",
            help="Repeatable, ANDed. COL OP VALUE; OP in {=,!=,=~,!~,<,>,<=,>=}.",
        ),
    ] = [],  # noqa: B006 - typer treats this as the option default; never mutated
    input_path: Annotated[
        Path | None,
        typer.Option("--input", "-i", help="Input CSV path (default: stdin)."),
    ] = None,
    output_path: Annotated[
        Path | None,
        typer.Option("--output", "-o", help="Output CSV path (default: stdout)."),
    ] = None,
    dry_run: DryRun = False,
    json_report: JsonReport = None,
    log_level: LogLevel = "INFO",
    show_version: ShowVersion = False,
) -> None:
    """Apply CSV column transformations."""
    del show_version
    prepare_context(
        ctx,
        name="csv-transform",
        category="text-processing",
        dry_run=dry_run,
        json_report=json_report,
        log_level=log_level,
    )
    cli = get_context(ctx)
    report = Report.start("csv-transform", "text-processing")
    for key, value in (
        ("select", select or ""),
        ("drop", drop or ""),
        ("rename_count", len(rename)),
        ("cast_count", len(cast)),
        ("where_count", len(where)),
        ("input", str(input_path) if input_path else "(stdin)"),
        ("output", str(output_path) if output_path else "(stdout)"),
        ("dry_run", cli.dry_run),
    ):
        report.set_param(key, value)

    try:
        plan = _build_plan(select, drop, rename, cast, where)
    except ValueError as e:
        fail(report, str(e), json_report=cli.json_report)

    if cli.dry_run:
        logger.info(
            "DRY-RUN: would apply plan (select=%d drop=%d rename=%d cast=%d where=%d)",
            len(plan.select),
            len(plan.drop),
            len(plan.rename),
            len(plan.casts),
            len(plan.wheres),
        )
        finalize_report(report, "dry-run", 0, json_report=cli.json_report)
        return

    try:
        counts = _run_transform(plan, input_path, output_path)
    except BadRecordsError as e:
        _record_counts(report, e.counts)
        fail(report, str(e), json_report=cli.json_report)
    except (ValueError, OSError, csv.Error) as e:
        # UnicodeDecodeError is a ValueError: input that is not UTF-8.
        fail(report, str(e), json_report=cli.json_report)
    _record_counts(report, counts)
    finalize_report(report, "success", 0, json_report=cli.json_report)


if __name__ == "__main__":
    app()
