#!/usr/bin/env python3
r"""Purpose: flatten nested JSON to dotted-path lines (gron-style).

Tags: json, gron, flatten, text-processing
Deps-Required:
Deps-Optional:
OS: both
Status: held
Held-Reason: `--unflatten` keeps the last of a repeated key inside a value instead of refusing it.

Convert nested JSON into one-line-per-leaf "dotted path" output. The
output is `grep`-friendly: every leaf is on its own line with its
full path from the root.

Example:
    {"a": {"b": [1, 2]}, "c": "hi"}

  flatten:
    .a.b[0] = 1
    .a.b[1] = 2
    .c = "hi"

  unflatten reconstructs the original JSON.

Pure stdlib. Inspired by `gron` (https://github.com/tomnomnom/gron),
which is the Go reference. This Python implementation is dependency-
free and round-trips losslessly via `--unflatten`: input that holds a
key twice in one object, or NaN or Infinity (not JSON, though Python
reads them), is refused rather than flattened with a loss. A number is
kept as the input spells it, both ways (`1e400`, `-0`,
`0.10000000000000000001` and `1.50` come back as written), never read
into a float that would round it or overflow to infinity.

`--unflatten` skips blank lines and lines starting with `#`. A list
index past the end fills the gap with null, as when unflattening a
filtered subset. A root line (` = {}` or ` = []`) may be followed by
lines that fill it; a scalar root may not.

The output is written only once the whole input has been converted,
so a failed run leaves an --output file as it was.

Exit status: 0 done; 2 the input could not be read or is not JSON
(flatten) or not PATH = VALUE lines (unflatten).

Examples:
  json-flatten.py < response.json
  curl -s api/v1/big | json-flatten.py | grep -E '\.email = '
  json-flatten.py --unflatten < flat.txt
"""

from __future__ import annotations

import json
import re
import sys
from collections.abc import Iterator
from pathlib import Path
from typing import Annotated, Any, Final, cast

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
from utilifex.files import OutputRefusedError, check_destination, replace_on_success, utf8_stream
from utilifex.log import get_logger
from utilifex.report import Report

logger = get_logger(__name__)

app = build_app(
    name="json-flatten",
    category="text-processing",
    help_text="Flatten nested JSON to dotted-path lines (gron-style).",
)

# Identifier that doesn't need quoting in the output path syntax.
_IDENT_RE: Final = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
# Reverse: parse `a.b[0]` / `a["x y"]`.
_TOKEN_RE: Final = re.compile(r'\.([A-Za-z_][A-Za-z0-9_]*)|\["((?:[^"\\]|\\.)*)"\]|\[(\d+)\]')


def _format_key(key: str) -> str:
    """Render `key` as `.foo` or `["foo bar"]` depending on shape."""
    if _IDENT_RE.match(key):
        return f".{key}"
    return f"[{json.dumps(key)}]"


class _Number(str):
    """A JSON number, kept as the text the input spells it.

    `json.loads` hands `parse_int` and `parse_float` the text of each number it matched in the
    RFC 8259 grammar; keeping that text, rather than an int or a float, loses nothing: a float
    rounds 0.10000000000000000001 to 0.1, overflows 1e400 to infinity, and reads -0 as 0.
    """

    __slots__ = ()


def _scalar(obj: Any) -> str:
    """A leaf value as JSON text: a number as it was spelled, anything else as json.dumps."""
    if isinstance(obj, _Number):
        return str.__str__(obj)
    return json.dumps(obj, allow_nan=False)


def _dump(obj: Any, level: int = 0) -> str:
    """`obj` as `json.dumps(obj, indent=2)` writes it, with each `_Number` as it was spelled."""
    inner = "  " * (level + 1)
    if isinstance(obj, dict) and obj:
        items = cast("dict[str, Any]", obj).items()
        body = ",\n".join(f"{inner}{json.dumps(k)}: {_dump(v, level + 1)}" for k, v in items)
        return f"{{\n{body}\n{'  ' * level}}}"
    if isinstance(obj, list) and obj:
        body = ",\n".join(f"{inner}{_dump(v, level + 1)}" for v in cast("list[Any]", obj))
        return f"[\n{body}\n{'  ' * level}]"
    if isinstance(obj, dict):
        return "{}"
    if isinstance(obj, list):
        return "[]"
    return _scalar(obj)


def _walk(obj: Any, path: str) -> Iterator[str]:
    """Yield 'PATH = VALUE' lines depth-first.

    Empty objects/arrays produce a single line so the structure round-
    trips: e.g. `{}` becomes `= {}`.
    """
    if isinstance(obj, dict):
        d = cast("dict[str, Any]", obj)
        if not d:
            yield f"{path} = {{}}"
            return
        for k, v in d.items():
            yield from _walk(v, path + _format_key(k))
    elif isinstance(obj, list):
        items_l = cast("list[Any]", obj)
        if not items_l:
            yield f"{path} = []"
            return
        for i, v in enumerate(items_l):
            yield from _walk(v, path + f"[{i}]")
    else:
        # Scalars: dump as JSON (so str -> quoted, null -> null, etc), a number as spelled.
        yield f"{path} = {_scalar(obj)}"


def _refuse_constant(name: str) -> Any:
    """`json.loads` hook: NaN, Infinity and -Infinity are not JSON (RFC 8259)."""
    msg = f"{name} is not a JSON value"
    raise ValueError(msg)


def _unique_keys(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    """`json.loads` hook: an object holding a key twice would lose one of the values."""
    out: dict[str, Any] = {}
    for key, value in pairs:
        if key in out:
            msg = f"key {key!r} appears twice in one object"
            raise ValueError(msg)
        out[key] = value
    return out


def _flatten(text: str) -> Iterator[str]:
    """Top-level entry: handle root path."""
    obj: Any = json.loads(
        text,
        parse_constant=_refuse_constant,
        object_pairs_hook=_unique_keys,
        parse_float=_Number,
        parse_int=_Number,
    )
    yield from _walk(obj, "")


def _split_line(line: str) -> tuple[list[str | int], str]:
    """`'.a.b[0] = 1'` -> (['a', 'b', 0], '1'). Quoted keys come out as str.

    The path is read token by token up to the first ' = ' outside a quoted
    key, so a key may itself contain ' = '. The root path is empty.
    """
    out: list[str | int] = []
    pos = 0
    while not line.startswith(" = ", pos):
        m = _TOKEN_RE.match(line, pos)
        if m is None:
            msg = f"expected 'PATH = VALUE', got: {line!r}"
            raise ValueError(msg)
        if m.group(1) is not None:
            out.append(m.group(1))
        elif m.group(2) is not None:
            # Decode JSON escapes inside the bracket-string.
            out.append(json.loads('"' + m.group(2) + '"'))
        else:
            out.append(int(m.group(3)))
        pos = m.end()
    return out, line[pos + len(" = ") :]


def _ensure_container(parent: Any, key: str | int, next_token: str | int) -> Any:
    """Ensure parent[key] is a container compatible with `next_token`.

    `next_token` says whether the next step indexes a dict (str) or
    list (int); we create the right empty container if missing.
    """
    empty: Any = {} if isinstance(next_token, str) else []
    if isinstance(key, int):
        if not isinstance(parent, list):
            msg = "path conflict: expected list at this level"
            raise ValueError(msg)
        plist = cast("list[Any]", parent)
        while len(plist) <= key:
            plist.append(None)
        if plist[key] is None:
            plist[key] = empty
        return plist[key]
    if not isinstance(parent, dict):
        msg = "path conflict: expected dict at this level"
        raise ValueError(msg)
    pdict = cast("dict[str, Any]", parent)
    if key not in pdict or pdict[key] is None:
        pdict[key] = empty
    return pdict[key]


def _assign(parent: Any, key: str | int, value: Any) -> None:
    """Set parent[key] = value, growing lists with None as needed."""
    if isinstance(key, int):
        if not isinstance(parent, list):
            msg = "path conflict: expected list at this level"
            raise ValueError(msg)
        plist = cast("list[Any]", parent)
        while len(plist) <= key:
            plist.append(None)
        plist[key] = value
        return
    if not isinstance(parent, dict):
        msg = "path conflict: expected dict at this level"
        raise ValueError(msg)
    pdict = cast("dict[str, Any]", parent)
    pdict[key] = value


# No root yet: distinct from a root line whose value is null.
_UNSET: Final = object()


def _parse_value(val_str: str) -> Any:
    """The JSON value on the right of ' = '."""
    try:
        return json.loads(
            val_str, parse_constant=_refuse_constant, parse_float=_Number, parse_int=_Number
        )
    except ValueError as e:
        msg = f"value is not valid JSON: {val_str!r} ({e})"
        raise ValueError(msg) from e


def _unflatten(text: str) -> object:
    """Parse 'PATH = VALUE' lines back into a JSON-able object."""
    root: Any = _UNSET
    for raw in text.splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("= "):
            # The root's line, ' = VALUE', lost its leading space to strip().
            line = " " + line
        path, val_str = _split_line(line)
        value = _parse_value(val_str)
        if not path:
            if root is not _UNSET:
                msg = f"a root line follows other lines: {raw!r}"
                raise ValueError(msg)
            root = value
            continue
        if root is _UNSET:
            root = {} if isinstance(path[0], str) else []
        cursor: Any = root
        for i in range(len(path) - 1):
            cursor = _ensure_container(cursor, path[i], path[i + 1])
        _assign(cursor, path[-1], value)
    return root if root is not _UNSET else {}


def _convert(text: str, *, unflatten: bool, report: Report) -> str:
    """The whole output for `text`, counted in the report; raise ValueError or RecursionError."""
    if unflatten:
        report.set_count("lines_in", len(text.splitlines()))
        return _dump(_unflatten(text)) + "\n"
    lines = list(_flatten(text))
    report.set_count("lines_out", len(lines))
    return "".join(line + "\n" for line in lines)


@app.callback(invoke_without_command=True)
def main(  # pyright: ignore[reportUnusedFunction] -- Typer registers it through the decorator
    ctx: typer.Context,
    unflatten: Annotated[
        bool,
        typer.Option(
            "--unflatten/--flatten",
            help="Reverse direction: read flat lines, emit JSON.",
        ),
    ] = False,
    input_path: Annotated[
        Path | None,
        typer.Option("--input", "-i", help="Input file (default: stdin)."),
    ] = None,
    output_path: Annotated[
        Path | None,
        typer.Option("--output", "-o", help="Output file (default: stdout)."),
    ] = None,
    dry_run: DryRun = False,
    json_report: JsonReport = None,
    log_level: LogLevel = "INFO",
    show_version: ShowVersion = False,
) -> None:
    """Flatten nested JSON to dotted-path lines (gron-style)."""
    del show_version
    prepare_context(
        ctx,
        name="json-flatten",
        category="text-processing",
        dry_run=dry_run,
        json_report=json_report,
        log_level=log_level,
    )
    cli = get_context(ctx)
    report = Report.start("json-flatten", "text-processing")
    report.set_param("unflatten", unflatten)
    report.set_param("input", str(input_path) if input_path else "(stdin)")
    report.set_param("output", str(output_path) if output_path else "(stdout)")
    # The output is written once the whole input is converted: a path it could not be written
    # to is refused now (utilifex.files.check_destination).
    if output_path is not None:
        try:
            check_destination(output_path)
        except OutputRefusedError as e:
            fail(report, str(e), json_report=cli.json_report)
    report.set_param("dry_run", cli.dry_run)

    if cli.dry_run:
        direction = "unflatten" if unflatten else "flatten"
        logger.info("DRY-RUN: would %s stdin/file -> stdout/file", direction)
        finalize_report(report, "dry-run", 0, json_report=cli.json_report)
        return

    try:
        text = (
            input_path.read_text(encoding="utf-8") if input_path else utf8_stream(sys.stdin).read()
        )
        output = _convert(text, unflatten=unflatten, report=report)
    except (OSError, ValueError) as e:
        # json.JSONDecodeError and UnicodeDecodeError are ValueErrors.
        fail(report, str(e), json_report=cli.json_report)
    except RecursionError:
        fail(report, "the input is nested too deeply to convert", json_report=cli.json_report)
    try:
        if output_path is None:
            utf8_stream(sys.stdout).write(output)
        else:
            with replace_on_success(output_path) as handle:
                handle.write(output)
    except OSError as e:
        fail(report, f"could not write the output: {e}", json_report=cli.json_report)
    finalize_report(report, "success", 0, json_report=cli.json_report)


if __name__ == "__main__":
    app()
