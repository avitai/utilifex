#!/usr/bin/env python3
r"""Purpose: filter NDJSON / logfmt log streams by structured field.

Tags: log, ndjson, logfmt, grep, filter, text-processing
Deps-Required:
Deps-Optional:
OS: both
Status: released

Reads a stream of NDJSON or logfmt log lines and emits only those
matching every supplied `--field` clause. Auto-detects the format
per line (line starts with `{` → JSON; otherwise → logfmt).

Filter clauses (repeatable; ANDed):

  --field NAME=VALUE     Exact match.
  --field NAME!=VALUE    Inequality.
  --field NAME=~REGEX    Regex match (Python re).
  --field NAME!~REGEX    Regex non-match.
  --field NAME~          Truthy (any non-empty value).

Modes:

  default                Print matching lines verbatim.
  --count BY             Print a summary table: counts per unique
                         value of BY across the matching lines.
  --json-out             Re-emit each matching line as compact NDJSON
                         (JSON input keeps its values and types; logfmt
                         input gets parsed and re-encoded as strings).

--count and --json-out are exclusive. A field a line does not have
reads as empty. Bytes that are not UTF-8 pass through unchanged.

A non-empty line that is neither a JSON object nor holds a logfmt
`key=value` pair cannot be filtered: it is counted, the rest of the
input is still filtered and printed, and the run exits 2, since the
line might have matched.

Exit status: 0 the whole input was read (whether or not any line
matched); 2 invalid options, an unreadable input, or a line that could
not be parsed.

Examples:
  cat app.log | structured-log-grep.py --field level=error
  cat app.log | structured-log-grep.py --field 'msg=~timeout' --count level
  journalctl -o json -u nginx | structured-log-grep.py \
      --field PRIORITY=3 --json-out
"""

from __future__ import annotations

import json
import re
import sys
from collections import Counter
from dataclasses import dataclass, field
from pathlib import Path
from typing import IO, Annotated, Any, Final, cast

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
from utilifex.files import utf8_stream
from utilifex.log import get_logger
from utilifex.report import Report

logger = get_logger(__name__)

app = build_app(
    name="structured-log-grep",
    category="text-processing",
    help_text="Filter NDJSON / logfmt log streams by structured field.",
)

# Operator table; at one position, a longer operator is tried before a shorter one.
FIELD_OPS: Final[tuple[str, ...]] = ("=~", "!~", "!=", "=", "~")
REGEX_OPS: Final[frozenset[str]] = frozenset({"=~", "!~"})
# How many unparseable line numbers the report names before "and more".
LINES_NAMED: Final = 10


def _empty_int_list() -> list[int]:
    """Typed factory."""
    return []


def _empty_counter() -> Counter[str]:
    """Typed factory."""
    return Counter()


@dataclass(frozen=True, slots=True)
class FieldClause:
    """One safe filter clause: NAME OP VALUE."""

    name: str
    op: str
    value: str
    pattern: re.Pattern[str] | None = None  # compiled when op uses regex

    def matches(self, fields: dict[str, str]) -> bool:
        """True when the line's field satisfies the clause; a missing field reads as ""."""
        cell = fields.get(self.name, "")
        if self.op == "~":
            return cell != ""
        if self.pattern is not None:
            return (self.pattern.search(cell) is not None) == (self.op == "=~")
        return (cell == self.value) == (self.op == "=")


def _parse_clause(raw: str) -> FieldClause:
    """`NAME OP VALUE` -> FieldClause; with the `~` (truthy) OP, VALUE must be empty."""
    try:
        name, op, value = split_condition(raw, FIELD_OPS)
    except ValueError as e:
        msg = f"--field: {e}"
        raise ValueError(msg) from e
    if op == "~" and value:
        msg = f"--field: NAME~ takes no value, got: {raw!r}"
        raise ValueError(msg)
    if op in REGEX_OPS:
        try:
            return FieldClause(name=name, op=op, value=value, pattern=re.compile(value))
        except re.error as e:
            msg = f"--field {name}{op}: invalid regex: {e}"
            raise ValueError(msg) from e
    return FieldClause(name=name, op=op, value=value)


# logfmt: key=value pairs; bare values quoted with " when they contain
# whitespace. Source: https://brandur.org/logfmt
_LOGFMT_PAIR_RE: Final = re.compile(
    r'([A-Za-z_][A-Za-z0-9_.-]*)=(?:"((?:[^"\\]|\\.)*)"|(\S*))',
)


def _parse_logfmt(line: str) -> dict[str, str]:
    """Parse one logfmt line into a flat str-keyed dict."""
    out: dict[str, str] = {}
    for m in _LOGFMT_PAIR_RE.finditer(line):
        key = m.group(1)
        if m.group(2) is not None:
            # unicode_escape reads bytes as Latin-1: escape the characters beyond it
            # first, so non-ASCII text survives and only the backslash escapes decode.
            value = m.group(2).encode("latin-1", "backslashreplace").decode("unicode_escape")
        else:
            value = m.group(3) or ""
        out[key] = value
    return out


def _parse_line(line: str) -> dict[str, str] | None:
    """Try JSON first; fall back to logfmt. None means unparseable."""
    stripped = line.lstrip()
    if not stripped:
        return None
    if stripped.startswith("{"):
        try:
            obj: Any = json.loads(line)
        except json.JSONDecodeError:
            return None
        if not isinstance(obj, dict):
            return None
        # Coerce values to str so the filter has a single shape.
        return {str(k): _stringify(v) for k, v in cast("dict[str, Any]", obj).items()}
    # A line holding no key=value pair is not logfmt.
    return _parse_logfmt(line) or None


def _stringify(v: Any) -> str:
    """Stable string representation for filter comparisons."""
    if v is None:
        return ""
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, int | float):
        return str(v)
    if isinstance(v, str):
        return v
    return json.dumps(v, separators=(",", ":"))


def _json_out_line(line: str, fields: dict[str, str]) -> str:
    """Compact NDJSON for a matching line: JSON input keeps its own values and types."""
    if line.lstrip().startswith("{"):
        return json.dumps(json.loads(line), separators=(",", ":"))
    return json.dumps(fields, separators=(",", ":"))


@dataclass(slots=True)
class Tally:
    """What one pass over the input saw."""

    total: int = 0
    matched: int = 0
    unparseable: list[int] = field(default_factory=_empty_int_list)
    counter: Counter[str] = field(default_factory=_empty_counter)


def _open_input(path: Path | None) -> IO[str]:
    """The input as text; bytes that are not UTF-8 are carried through as surrogates."""
    if path is None:
        return utf8_stream(sys.stdin, errors="surrogateescape")
    return path.open("r", encoding="utf-8", errors="surrogateescape")


def _filter(fh: IO[str], clauses: list[FieldClause], count_by: str, *, json_out: bool) -> Tally:
    """Write each matching line (or tally it with --count) and return what was seen."""
    tally = Tally()
    for number, raw in enumerate(fh, start=1):
        line = raw.rstrip("\n")
        if not line.strip():
            continue
        tally.total += 1
        fields = _parse_line(line)
        if fields is None:
            tally.unparseable.append(number)
            continue
        if not all(c.matches(fields) for c in clauses):
            continue
        tally.matched += 1
        if count_by:
            tally.counter[fields.get(count_by, "(missing)")] += 1
        else:
            sys.stdout.write((_json_out_line(line, fields) if json_out else line) + "\n")
    for value, n in tally.counter.most_common():
        sys.stdout.write(f"{n}\t{value}\n")
    return tally


def _record(report: Report, tally: Tally) -> None:
    """Counts, and an error naming the lines that could not be parsed."""
    report.set_count("lines_total", tally.total)
    report.set_count("lines_matched", tally.matched)
    report.set_count("lines_unparseable", len(tally.unparseable))
    report.set_count("unique_values", len(tally.counter))
    if tally.unparseable:
        shown = ", ".join(str(n) for n in tally.unparseable[:LINES_NAMED])
        more = " and more" if len(tally.unparseable) > LINES_NAMED else ""
        report.add_error(
            f"{len(tally.unparseable)} line(s) are neither JSON objects nor logfmt: "
            f"line {shown}{more}"
        )


@app.callback(invoke_without_command=True)
def main(  # pyright: ignore[reportUnusedFunction] -- Typer registers it through the decorator
    ctx: typer.Context,
    field: Annotated[
        list[str],
        typer.Option(
            "--field",
            help="Repeatable, ANDed. NAME OP VALUE; OP in {=,!=,=~,!~,~}.",
        ),
    ] = [],  # noqa: B006 - typer treats this as the option default; never mutated
    count_by: Annotated[
        str,
        typer.Option(
            "--count",
            help="Summarize counts per unique value of this field instead of printing lines.",
        ),
    ] = "",
    json_out: Annotated[
        bool,
        typer.Option(
            "--json-out/--no-json-out",
            help="Re-emit each matching line as canonical NDJSON.",
        ),
    ] = False,
    input_path: Annotated[
        Path | None,
        typer.Option("--input", "-i", help="Input file (default: stdin)."),
    ] = None,
    dry_run: DryRun = False,
    json_report: JsonReport = None,
    log_level: LogLevel = "INFO",
    show_version: ShowVersion = False,
) -> None:
    """Filter NDJSON / logfmt log streams by structured field."""
    del show_version
    prepare_context(
        ctx,
        name="structured-log-grep",
        category="text-processing",
        dry_run=dry_run,
        json_report=json_report,
        log_level=log_level,
    )
    cli = get_context(ctx)
    report = Report.start("structured-log-grep", "text-processing")
    report.set_param("field_count", str(len(field)))
    report.set_param("count_by", count_by)
    report.set_param("json_out", json_out)
    report.set_param("input", str(input_path) if input_path else "(stdin)")
    report.set_param("dry_run", cli.dry_run)

    if count_by and json_out:
        fail(report, "--count and --json-out cannot be used together", json_report=cli.json_report)
    try:
        clauses = [_parse_clause(c) for c in field]
    except ValueError as e:
        fail(report, str(e), json_report=cli.json_report)

    if cli.dry_run:
        logger.info("DRY-RUN: would filter with %d clause(s)", len(clauses))
        finalize_report(report, "dry-run", 0, json_report=cli.json_report)
        return

    utf8_stream(sys.stdout, errors="surrogateescape")
    try:
        with _open_input(input_path) as fh:
            tally = _filter(fh, clauses, count_by, json_out=json_out)
    except OSError as e:
        fail(report, f"could not read the input: {e}", json_report=cli.json_report)
    _record(report, tally)
    if tally.unparseable:
        logger.error("%s", report.errors[-1])
        finalize_report(report, "failure", 2, json_report=cli.json_report)
        raise typer.Exit(code=2)
    finalize_report(report, "success", 0, json_report=cli.json_report)


if __name__ == "__main__":
    app()
