#!/usr/bin/env python3
r"""Purpose: lint PostgreSQL migration files for zero-downtime hazards.

Tags: database, postgres, migration, lint, safety
Deps-Required:
Deps-Optional:
OS: both
Status: held
Held-Reason: statements are matched by pattern, not parsed, so unsafe forms its README names pass.

Reads one or more `.sql` migration files and reports patterns that
acquire blocking locks on busy tables. Each finding has a severity:

  page   : production-incident-grade (locks the table for minutes
            on a multi-million-row table; will time out connections).
  ticket : eventually destructive or forces a backfill (DROP COLUMN,
            ADD COLUMN with volatile default, ALTER COLUMN TYPE).
  info   : legal-but-noteworthy (missing lock_timeout, unbounded UPDATE).

Encoded patterns (Postgres-flavored; non-exhaustive):

  PG-INDEX-NOCONCURRENT  CREATE INDEX without CONCURRENTLY (page)
  PG-INDEX-DROPNOCONCURR DROP INDEX without CONCURRENTLY (page)
  PG-NOTNULL-DEFAULT     ADD COLUMN ... DEFAULT <volatile> (page)
  PG-UNIQUE-CONSTRAINT   ALTER TABLE ADD CONSTRAINT ... UNIQUE (page)
  PG-COLUMN-RETYPE       ALTER COLUMN TYPE (ticket; full table rewrite)
  PG-DROP-COLUMN         DROP COLUMN (ticket; destructive)
  PG-RENAME-COLUMN       RENAME COLUMN (ticket; breaks readers)
  PG-MISSING-LOCKTIMEOUT no SET lock_timeout in file (info)
  PG-UNBOUNDED-UPDATE    UPDATE without WHERE clause (info; full-table)

Comments are read the way PostgreSQL's lexer reads them: a `--` or `/*`
inside a quoted string, a quoted identifier or a dollar-quoted body is
text. Line numbers are those of the file.

Exit 0 when no finding reaches --fail-on, 1 when one does, 2 when the
path is missing, holds no .sql file, or a file or directory under it
cannot be read (the rest are still scanned).

Migration linters this overlaps with: Atlas migrate lint and Squawk.
This is a zero-deps Python alternative for projects that want the
rules inlined in the repo.

Examples:
  migration-safety-checker.py --path migrations/
  migration-safety-checker.py --path migrations/ --fail-on ticket
  migration-safety-checker.py --path migrations/ --json-report=/tmp/m.json
"""

from __future__ import annotations

import os
import re
from dataclasses import dataclass, field
from pathlib import Path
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
    record_error,
)
from utilifex.files import input_problem
from utilifex.log import get_logger
from utilifex.report import Report

logger = get_logger(__name__)

app = build_app(
    name="migration-safety-checker",
    category="database",
    help_text="Lint PostgreSQL migration files for zero-downtime hazards.",
)

Severity = Literal["info", "ticket", "page"]
DEFAULT_FAIL_ON: Final = "page"

SEVERITY_RANK: Final[dict[str, int]] = {
    "info": 10,
    "ticket": 30,
    "page": 50,
}


@dataclass(frozen=True, slots=True)
class Rule:
    """One detection rule."""

    code: str
    severity: Literal["info", "ticket", "page"]
    description: str
    pattern: re.Pattern[str]
    # If true, the pattern *must NOT* match anywhere in the file
    # (e.g. lock_timeout absence). Defaults to "the line that matches is bad".
    file_level: bool = False


# Patterns are intentionally simple: false-positives are preferable to
# false-negatives. The `(?i)` prefix makes them case-insensitive.

# A plain or double-quoted SQL identifier.
_IDENT: Final = r'(?:"[^"]+"|\w+)'
RULES: Final[tuple[Rule, ...]] = (
    Rule(
        code="PG-INDEX-NOCONCURRENT",
        severity="page",
        description="CREATE INDEX without CONCURRENTLY locks the table for the duration",
        pattern=re.compile(
            r"(?im)^\s*create\s+(?:unique\s+)?index\b(?!\s+concurrently\b)",
        ),
    ),
    Rule(
        code="PG-INDEX-DROPNOCONCURR",
        severity="page",
        description="DROP INDEX without CONCURRENTLY locks the table",
        pattern=re.compile(r"(?im)^\s*drop\s+index\b(?!\s+concurrently\b)"),
    ),
    Rule(
        code="PG-NOTNULL-DEFAULT",
        severity="page",
        description=(
            "ADD COLUMN ... DEFAULT <volatile expr> rewrites the table and its indexes, "
            "NOT NULL or not; PG <11 rewrites for any non-null default"
        ),
        # Catches `ADD COLUMN x ... DEFAULT clock_timestamp()` / `random()` /
        # `gen_random_uuid()` / `nextval()`: volatile in pg_proc. now() and
        # CURRENT_TIMESTAMP are stable, so PG >= 11 stores them without a rewrite.
        pattern=re.compile(
            r"(?im)\badd\s+column\b[^;]*\bdefault\b\s*(?:clock_timestamp\(|random\(|"
            r"gen_random_uuid\(|nextval\()",
        ),
    ),
    Rule(
        code="PG-UNIQUE-CONSTRAINT",
        severity="page",
        description=(
            "ALTER TABLE ADD CONSTRAINT ... UNIQUE acquires ACCESS EXCLUSIVE; "
            "use CREATE UNIQUE INDEX CONCURRENTLY then ADD CONSTRAINT ... USING INDEX"
        ),
        pattern=re.compile(
            r"(?im)\balter\s+table\b[^;]*\badd\s+constraint\b[^;]*\bunique\b"
            r"(?!\s+using\s+index\b)",
        ),
    ),
    Rule(
        code="PG-COLUMN-RETYPE",
        severity="ticket",
        description="ALTER COLUMN TYPE forces a full table rewrite for non-trivial changes",
        pattern=re.compile(
            rf"(?im)\balter\s+column\s+{_IDENT}\s+(?:set\s+data\s+)?type\b",
        ),
    ),
    Rule(
        code="PG-DROP-COLUMN",
        severity="ticket",
        description="DROP COLUMN is destructive; deploy a no-op-from-app first",
        pattern=re.compile(r"(?im)\balter\s+table\b[^;]*\bdrop\s+column\b"),
    ),
    Rule(
        code="PG-RENAME-COLUMN",
        severity="ticket",
        description="RENAME COLUMN breaks running readers; deploy a temp-column phase first",
        pattern=re.compile(r"(?im)\balter\s+table\b[^;]*\brename\s+column\b"),
    ),
    Rule(
        code="PG-UNBOUNDED-UPDATE",
        severity="info",
        description="UPDATE without WHERE rewrites every row",
        # `[^;]` rather than `.`: the statement may span lines.
        pattern=re.compile(
            rf"(?im)^\s*update\s+{_IDENT}(?:\.{_IDENT})?\s+set\b(?:(?!\bwhere\b)[^;])*;",
        ),
    ),
    Rule(
        code="PG-MISSING-LOCKTIMEOUT",
        severity="info",
        description="No `SET lock_timeout`: a stuck lock can block all writers indefinitely",
        pattern=re.compile(r"(?im)\bset\s+(?:(?:session|local)\s+)?lock_timeout\b"),
        file_level=True,
    ),
)


@dataclass(frozen=True, slots=True)
class Finding:
    """One rule-match in a file."""

    file: str
    line: int
    rule: str
    severity: str
    description: str
    sample: str


def _empty_findings() -> list[Finding]:
    """Typed factory."""
    return []


@dataclass(slots=True)
class FileResult:
    """All findings in one file."""

    path: Path
    findings: list[Finding] = field(default_factory=_empty_findings)
    max_severity_rank: int = 0


_DOLLAR_TAG: Final = re.compile(r"\$(?:[A-Za-z_][A-Za-z_0-9]*)?\$")


def _blank(text: str) -> str:
    """Spaces in place of every character but newlines, so offsets and line numbers hold."""
    return re.sub(r"[^\n]", " ", text)


def _skip_quoted(text: str, i: int) -> int:
    """Offset just past the quoted string, identifier or dollar-quoted body starting at i."""
    quote = text[i]
    if quote == "$":
        tag = _DOLLAR_TAG.match(text, i)
        if tag is None:
            return i + 1
        close = text.find(tag.group(0), tag.end())
        return len(text) if close < 0 else close + len(tag.group(0))
    j = i + 1
    while j < len(text):
        if text[j] == quote:
            if text[j + 1 : j + 2] != quote:  # a doubled quote is the quote character itself
                return j + 1
            j += 1
        j += 1
    return len(text)


def _strip_comments(text: str) -> str:
    """Blank out SQL `--` and `/* ... */` comments, keeping offsets and line numbers.

    Strings, quoted identifiers and dollar-quoted bodies are left alone. Block comments nest,
    as in PostgreSQL.
    """
    out: list[str] = []
    i = 0
    while i < len(text):
        two = text[i : i + 2]
        if text[i] in "'\"$":
            end = _skip_quoted(text, i)
            out.append(text[i:end])
            i = end
        elif two == "--":
            end = text.find("\n", i)
            end = len(text) if end < 0 else end
            out.append(_blank(text[i:end]))
            i = end
        elif two == "/*":
            end, depth = i + 2, 1
            while end < len(text) and depth:
                pair = text[end : end + 2]
                depth += {"/*": 1, "*/": -1}.get(pair, 0)
                end += 2 if pair in ("/*", "*/") else 1
            out.append(_blank(text[i:end]))
            i = end
        else:
            out.append(text[i])
            i += 1
    return "".join(out)


def _line_no_for(text: str, offset: int) -> int:
    """1-based line number for a string offset."""
    return text.count("\n", 0, offset) + 1


def _scan_file(path: Path) -> FileResult:
    """Run every rule against one file. Raises OSError when it cannot be read."""
    # Undecodable bytes are replaced: the rules match ASCII keywords, never the bytes.
    text = path.read_text(encoding="utf-8", errors="replace")
    stripped = _strip_comments(text)
    result = FileResult(path=path)

    # `file_level=True` rules: pattern must match somewhere; absence is the finding.
    for rule in RULES:
        if rule.file_level:
            if not rule.pattern.search(stripped):
                result.findings.append(
                    Finding(
                        file=str(path),
                        line=1,
                        rule=rule.code,
                        severity=rule.severity,
                        description=rule.description,
                        sample="",
                    )
                )
                rank = SEVERITY_RANK[rule.severity]
                result.max_severity_rank = max(result.max_severity_rank, rank)
            continue
        for m in rule.pattern.finditer(stripped):
            # A leading `\s*` may span blank lines; the finding is where the statement starts.
            start = m.start() + len(m.group(0)) - len(m.group(0).lstrip())
            line = _line_no_for(stripped, start)
            sample = stripped[start : start + 200].splitlines()[0]
            result.findings.append(
                Finding(
                    file=str(path),
                    line=line,
                    rule=rule.code,
                    severity=rule.severity,
                    description=rule.description,
                    sample=sample.strip()[:160],
                )
            )
            rank = SEVERITY_RANK[rule.severity]
            result.max_severity_rank = max(result.max_severity_rank, rank)
    return result


def _gather_files(root: Path, suffixes: tuple[str, ...]) -> tuple[list[Path], list[str]]:
    """Every file under `root` whose suffix matches, and the directories that could not be read."""
    if root.is_file():
        return [root], []
    unreadable: list[str] = []

    def on_error(e: OSError) -> None:
        unreadable.append(f"cannot read directory {e.filename}: {e.strerror}")

    out: list[Path] = []
    for dirpath, _dirs, names in os.walk(root, onerror=on_error):
        out.extend(Path(dirpath) / n for n in names if Path(n).suffix.lower() in suffixes)
    return sorted(out), unreadable


def _log_finding(report: Report, f: Finding) -> None:
    line = f"{f.file}:{f.line} [{f.severity}] {f.rule}: {f.description}"
    if f.severity == "page":
        logger.error("%s", line)
        report.add_error(f"{f.file}:{f.line} {f.rule}: {f.description}")
    elif f.severity == "ticket":
        logger.warning("%s", line)
        report.add_warning(f"{f.file}:{f.line} {f.rule}: {f.description}")
    else:
        logger.info("%s", line)
    if f.sample:
        logger.info("    %s", f.sample)


def _scan_all(
    report: Report, files: list[Path], unreadable: list[str]
) -> tuple[int, dict[str, int]]:
    """Scan every file; return the highest severity rank found and the count per severity."""
    max_rank = 0
    counts = dict.fromkeys(SEVERITY_RANK, 0)
    for p in files:
        try:
            result = _scan_file(p)
        except OSError as e:
            unreadable.append(f"cannot read {p}: {e.strerror}")
            continue
        max_rank = max(max_rank, result.max_severity_rank)
        for f in result.findings:
            counts[f.severity] += 1
            _log_finding(report, f)
    return max_rank, counts


@app.callback(invoke_without_command=True)
def main(  # pyright: ignore[reportUnusedFunction] -- Typer registers it through the decorator
    ctx: typer.Context,
    path: Annotated[
        Path,
        typer.Option(
            "--path",
            "-p",
            help="Directory or single file to scan.",
        ),
    ] = Path("migrations"),
    fail_on: Annotated[
        Severity,
        typer.Option(
            "--fail-on",
            help="Severity to fail at: page|ticket|info (default: page).",
        ),
    ] = DEFAULT_FAIL_ON,
    dry_run: DryRun = False,
    json_report: JsonReport = None,
    log_level: LogLevel = "INFO",
    show_version: ShowVersion = False,
) -> None:
    """Lint PostgreSQL migration files for zero-downtime hazards."""
    del show_version
    prepare_context(
        ctx,
        name="migration-safety-checker",
        category="database",
        dry_run=dry_run,
        json_report=json_report,
        log_level=log_level,
    )
    cli = get_context(ctx)
    report = Report.start("migration-safety-checker", "database")
    report.set_param("path", str(path))
    report.set_param("fail_on", fail_on)
    report.set_param("dry_run", cli.dry_run)

    # A file or a directory; any other answer from stat(2), a name too long included, is the
    # reason the path cannot be scanned.
    if (problem := input_problem(path)) not in (None, "not a regular file"):
        fail(report, f"path {path}: {problem}", json_report=cli.json_report)

    files, unreadable = _gather_files(path, suffixes=(".sql",))
    report.set_count("files_scanned", len(files))
    if not files and not unreadable:
        fail(
            report,
            f"no .sql files found under {path}: nothing was checked",
            json_report=cli.json_report,
        )

    if cli.dry_run:
        for p in files:
            logger.info("DRY-RUN: would scan %s", p)
        finalize_report(report, "dry-run", 0, json_report=cli.json_report)
        return

    max_rank, counts = _scan_all(report, files, unreadable)
    report.set_count("findings_total", sum(counts.values()))
    for severity, count in counts.items():
        report.set_count(f"findings_{severity}", count)
    logger.info(
        "summary: %d files; %d page, %d ticket, %d info",
        len(files),
        counts["page"],
        counts["ticket"],
        counts["info"],
    )
    if unreadable:
        for message in unreadable:
            record_error(report, message)
        fail(
            report,
            f"{len(unreadable)} file(s) or directories could not be read",
            json_report=cli.json_report,
        )

    rc = 1 if max_rank >= SEVERITY_RANK[fail_on] else 0
    finalize_report(report, "success" if rc == 0 else "failure", rc, json_report=cli.json_report)
    if rc != 0:
        raise typer.Exit(code=rc)


if __name__ == "__main__":
    app()
