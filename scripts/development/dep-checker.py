#!/usr/bin/env python3
r"""Purpose: verify required commands match a spec file.

Tags: deps, verification, preflight
Deps-Required:
Deps-Optional:
OS: both
Status: released

Reads a TOML spec listing required commands (and optional version
constraints) and verifies each one is installed at an acceptable
version. Designed as a deploy preflight: if the spec changes (e.g. a
new tool gets added) the next deploy fails fast instead of silently
running with a missing dependency.

Spec format (`deps.toml`):

    [requires.rsync]
    min = "3.0.0"
    version_arg = "--version"
    version_re = '^rsync\s+version\s+(\S+)'

    [requires.docker]
    min = "20.10"

    [optional.parallel]
    # Optional dep; missing is reported as a warning, not an error.

Keys per entry: `min` (a version such as "3.0.0"), `version_arg` (default
"--version"), `version_re` (a regex whose first group, or whole match, is the
version; default: the first "N.N[.N[.N]]" in the output). Any other key, an entry
that is not a table, a section other than `requires` and `optional`, a spec with no
entry, a `min` that is not a version and a `version_re` that does not compile are
errors in the spec.

The version command runs only for an entry with a `min`. A version command that
exits non-zero, times out, or prints no version is a check that could not be done.

Exit codes: 0 if all required deps satisfy the spec, 1 if any required
dep is missing or fails its version constraint (or, with --fail-on-optional, an
optional one is missing), 2 on a bad spec or a version that could not be read.
"""

from __future__ import annotations

import re
import shutil
import subprocess
import tomllib
from dataclasses import dataclass
from pathlib import Path
from typing import Annotated, Final, cast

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
    name="dep-checker",
    category="development",
    help_text="Verify required commands match a spec file.",
)

DEFAULT_VERSION_ARG: Final = "--version"
GENERIC_VERSION_RE: Final = re.compile(r"(\d+(?:\.\d+){1,3})")
VERSION_TIMEOUT_S: Final = 5
SECTIONS: Final = {"requires": True, "optional": False}
ENTRY_KEYS: Final = frozenset({"min", "version_arg", "version_re"})


class SpecError(Exception):
    """The spec file cannot be used."""


class CheckError(Exception):
    """A dependency's version could not be read."""


@dataclass(frozen=True, slots=True)
class DepSpec:
    """One row of the spec: what the user requires of `name`."""

    name: str
    required: bool
    min_version: str | None
    version_arg: str
    version_re: re.Pattern[str]


@dataclass(frozen=True, slots=True)
class DepResult:
    """Outcome of checking one DepSpec on this host."""

    spec: DepSpec
    found: bool
    path: str | None
    detected_version: str | None
    ok: bool
    reason: str


def _parse_entry(name: str, body: object, required: bool) -> DepSpec:
    """One `[requires.NAME]` or `[optional.NAME]` table."""
    if not isinstance(body, dict):
        raise SpecError(f"{name}: expected a table such as [requires.{name}]")
    cfg = cast("dict[str, object]", body)
    unknown = sorted(set(cfg) - ENTRY_KEYS)
    if unknown:
        raise SpecError(f"{name}: unknown key(s) {', '.join(unknown)}")
    min_v = cfg.get("min")
    if min_v is not None and not _version_tuple(str(min_v)):
        raise SpecError(f"{name}: min = {min_v!r} is not a version")
    version_re_raw = cfg.get("version_re")
    try:
        pattern = re.compile(str(version_re_raw)) if version_re_raw else GENERIC_VERSION_RE
    except re.error as e:
        raise SpecError(f"{name}: version_re does not compile: {e}") from e
    return DepSpec(
        name=name,
        required=required,
        min_version=str(min_v) if min_v is not None else None,
        version_arg=str(cfg.get("version_arg", DEFAULT_VERSION_ARG)),
        version_re=pattern,
    )


def _parse_spec(path: Path) -> list[DepSpec]:
    """Parse the TOML spec file into a list of `DepSpec`s; SpecError says what is wrong."""
    try:
        raw = tomllib.loads(path.read_text(encoding="utf-8"))
    except (tomllib.TOMLDecodeError, OSError, UnicodeDecodeError) as e:
        raise SpecError(f"could not read {path}: {e}") from e
    unknown = sorted(set(raw) - set(SECTIONS))
    if unknown:
        raise SpecError(
            f"unknown section(s) {', '.join(unknown)}: use [requires.X] or [optional.X]"
        )
    out: list[DepSpec] = []
    for section_name, required in SECTIONS.items():
        section = raw.get(section_name, {})
        if not isinstance(section, dict):
            raise SpecError(f"[{section_name}] must hold tables such as [{section_name}.rsync]")
        for name, body in cast("dict[str, object]", section).items():
            out.append(_parse_entry(name, body, required))
    if not out:
        raise SpecError(f"{path} lists no dependency")
    return out


def _detect_version(cmd: str, version_arg: str, pattern: re.Pattern[str]) -> str:
    """Run `cmd <version_arg>` and extract the version; CheckError when it cannot."""
    try:
        result = subprocess.run(  # noqa: S603 - argv list, no shell
            [cmd, version_arg],
            check=False,
            capture_output=True,
            text=True,
            timeout=VERSION_TIMEOUT_S,
        )
    except subprocess.TimeoutExpired as e:
        raise CheckError(f"`{cmd} {version_arg}` timed out after {VERSION_TIMEOUT_S}s") from e
    except OSError as e:
        raise CheckError(f"`{cmd} {version_arg}` could not run: {e}") from e
    if result.returncode != 0:
        raise CheckError(f"`{cmd} {version_arg}` exited {result.returncode}")
    match = pattern.search((result.stdout or "") + "\n" + (result.stderr or ""))
    if match is None:
        raise CheckError(f"`{cmd} {version_arg}` printed no version matching {pattern.pattern!r}")
    return match.group(1) if match.groups() else match.group(0)


def _version_tuple(v: str) -> tuple[int, ...]:
    """Best-effort numeric tuple for "1.2.3" / "v3.0" / "20.10.21+1" etc."""
    cleaned = re.split(r"[^0-9.]", v.lstrip("vV"), maxsplit=1)[0]
    parts: list[int] = []
    for piece in cleaned.split("."):
        try:
            parts.append(int(piece))
        except ValueError:
            break
    return tuple(parts)


def _meets_min(found: str, required: str) -> bool:
    """True if `found` is at-least `required` (semver-ish); missing parts count as 0."""
    found_t = _version_tuple(found)
    required_t = _version_tuple(required)
    if not found_t or not required_t:
        return False
    width = max(len(found_t), len(required_t))
    pad = (0,) * width
    return (found_t + pad)[:width] >= (required_t + pad)[:width]


def _check_one(spec: DepSpec) -> DepResult:
    """Resolve a single DepSpec on this host; CheckError when its version cannot be read."""
    located = shutil.which(spec.name)
    if located is None:
        return DepResult(spec, False, None, None, not spec.required, "not installed")
    if spec.min_version is None:
        return DepResult(spec, True, located, None, True, "ok (no version constraint)")
    version = _detect_version(spec.name, spec.version_arg, spec.version_re)
    if _meets_min(version, spec.min_version):
        return DepResult(
            spec, True, located, version, True, f"ok ({version} >= {spec.min_version})"
        )
    reason = f"too old: have {version}, need >= {spec.min_version}"
    return DepResult(spec, True, located, version, False, reason)


def _format_human(results: list[DepResult]) -> list[str]:
    """Render results as human-readable lines."""
    lines: list[str] = []
    for r in results:
        marker = " " if r.ok else "!"
        kind = "required" if r.spec.required else "optional"
        lines.append(f"  {marker} {r.spec.name:<24} [{kind:<8}] {r.reason}")
    return lines


@app.callback(invoke_without_command=True)
def main(  # pyright: ignore[reportUnusedFunction] -- Typer registers it through the decorator
    ctx: typer.Context,
    spec: Annotated[
        Path,
        typer.Option("--spec", "-s", help="Path to TOML spec file."),
    ] = Path("deps.toml"),
    only: Annotated[
        str | None,
        typer.Option("--only", help="Check only this single dep name."),
    ] = None,
    fail_on_optional: Annotated[
        bool,
        typer.Option(
            "--fail-on-optional/--no-fail-on-optional",
            help="If true, missing optional deps also exit non-zero.",
        ),
    ] = False,
    dry_run: DryRun = False,
    json_report: JsonReport = None,
    log_level: LogLevel = "INFO",
    version: ShowVersion = False,
) -> None:
    """Verify the host meets the dependency spec."""
    del version
    prepare_context(
        ctx,
        name="dep-checker",
        category="development",
        dry_run=dry_run,
        json_report=json_report,
        log_level=log_level,
    )
    cli = get_context(ctx)
    report = Report.start("dep-checker", "development")
    report.set_param("spec", str(spec))
    report.set_param("only", only or "")
    report.set_param("fail_on_optional", fail_on_optional)
    report.set_param("dry_run", cli.dry_run)

    if (problem := input_problem(spec)) is not None:
        fail(report, f"spec file {spec}: {problem}", json_report=cli.json_report)
    try:
        specs = _select(_parse_spec(spec), only)
    except SpecError as e:
        fail(report, str(e), json_report=cli.json_report)
    if cli.dry_run:
        logger.info("DRY-RUN: would check %d deps from %s", len(specs), spec)
        for s in specs:
            kind = "required" if s.required else "optional"
            logger.info("  %s [%s] min=%s", s.name, kind, s.min_version or "(any)")
        finalize_report(report, "dry-run", 0, json_report=cli.json_report)
        return
    results, unchecked = _check_all(specs)
    rc = _summarise(report, results, unchecked, fail_on_optional)
    finalize_report(report, "success" if rc == 0 else "failure", rc, json_report=cli.json_report)
    if rc != 0:
        raise typer.Exit(code=rc)


def _select(specs: list[DepSpec], only: str | None) -> list[DepSpec]:
    """The entries --only keeps (all of them without it)."""
    if not only:
        return specs
    kept = [s for s in specs if s.name == only]
    if not kept:
        raise SpecError(f"no dep named {only!r} in spec")
    return kept


def _check_all(specs: list[DepSpec]) -> tuple[list[DepResult], list[str]]:
    """Check every entry; the second list names the ones whose version could not be read."""
    results: list[DepResult] = []
    unchecked: list[str] = []
    for s in specs:
        try:
            results.append(_check_one(s))
        except CheckError as e:
            unchecked.append(f"{s.name}: {e}")
    return results, unchecked


def _summarise(
    report: Report, results: list[DepResult], unchecked: list[str], fail_on_optional: bool
) -> int:
    """Log and record the outcome; return the exit status."""
    for line in _format_human(results):
        logger.info(line)
    n_required_failing = sum(1 for r in results if r.spec.required and not r.ok)
    n_optional_missing = sum(1 for r in results if not r.spec.required and not r.found)
    report.set_count("total", len(results) + len(unchecked))
    report.set_count("required_failing", n_required_failing)
    report.set_count("optional_missing", n_optional_missing)
    report.set_count("unchecked", len(unchecked))
    for r in results:
        if not r.ok and r.spec.required:
            report.add_error(f"{r.spec.name}: {r.reason}")
        elif not r.found and not r.spec.required:
            report.add_warning(f"{r.spec.name}: {r.reason}")
    for message in unchecked:
        record_error(report, f"could not check {message}")
    if unchecked:
        return 2
    if n_required_failing or (fail_on_optional and n_optional_missing):
        return 1
    return 0


if __name__ == "__main__":
    app()
