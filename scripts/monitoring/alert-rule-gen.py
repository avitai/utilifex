#!/usr/bin/env python3
r"""Purpose: generate multi-window burn-rate SLO alert rules for Prometheus.

Tags: prometheus, slo, alerting, sre, burn-rate
Deps-Required:
Deps-Optional: promtool
OS: both
Status: released

Reads a TOML spec describing one or more SLOs and emits a Prometheus
rule file containing, per SLO:

  - Recording rules `slo:sli_error:ratio_rate<W>` for the windows 5m,
    30m, 1h, 2h, 6h, 1d and 3d, labelled `slo` and `window`.
  - Two multi-window, multi-burn-rate alerts, the four tiers the Google
    SRE Workbook ("Alerting on SLOs") recommends for a 30-day SLO, as the
    generator sloth renders them:

        page    1h and 5m   above 14.4x the error budget  (2% of budget)
             or 6h and 30m  above 6x                     (5% of budget)
        ticket  1d and 2h   above 3x                     (10% of budget)
             or 3d and 6h   above 1x                     (10% of budget)

    The two windows of a tier are joined with `and`, the two tiers of a
    severity with `or`; each side is `max(...) without (window)`, so the
    sides match although their `window` labels differ.

Spec format (`slos.toml`):

    [[slo]]
    name = "api-availability"       # letters, digits, "_" and "-"; unique
    description = "API responds 2xx within 1s"
    objective = 99.9                # percent over the slo_window
    slo_window = "30d"              # the only window the tiers are for
    sli = '''
    sum(rate(http_requests_total{job="api",status=~"5.."}[%WINDOW%]))
    /
    sum(rate(http_requests_total{job="api"}[%WINDOW%]))
    '''
    [slo.labels]                    # added to both alerts
    team = "platform"
    severity_page = "page"          # the page alert's severity label (default page)
    severity_ticket = "ticket"      # the ticket alert's (default ticket)

The SLI is the error ratio. The literal string `%WINDOW%` is substituted
with each recording window. A spec the script cannot use (a duplicate
name, a label name Prometheus would refuse, a window other than 30d)
exits 2 and writes nothing.

With `--validate`, the rules are checked with `promtool check rules`
before they are written; promtool missing, or rejecting them, exits 2
and leaves the output untouched. A file output is replaced atomically.

Examples:
  alert-rule-gen.py --spec slos.toml --output api-rules.yml
  alert-rule-gen.py --spec slos.toml --output - --validate
"""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import sys
import tempfile
import tomllib
from dataclasses import dataclass, field
from decimal import Decimal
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
)
from utilifex.files import OutputRefusedError, check_destination, replace_on_success, utf8_stream
from utilifex.log import get_logger
from utilifex.report import Report

logger = get_logger(__name__)

app = build_app(
    name="alert-rule-gen",
    category="monitoring",
    help_text="Generate multi-window burn-rate SLO alerts for Prometheus.",
)


@dataclass(frozen=True, slots=True)
class Tier:
    """One burn-rate tier: both windows above `burn_rate` times the error budget."""

    long_window: str
    short_window: str
    burn_rate: float


# The Workbook's tiers for a 30-day SLO (sloth's google-30d.yaml has the same):
# page at 2% of the budget in 1h (14.4x) and 5% in 6h (6x); ticket at 10% in 1d
# (3x) and 10% in 3d (1x). Each short window is 1/12 of its long one.
SEVERITY_TIERS: Final[dict[str, tuple[Tier, Tier]]] = {
    "page": (Tier("1h", "5m", 14.4), Tier("6h", "30m", 6.0)),
    "ticket": (Tier("1d", "2h", 3.0), Tier("3d", "6h", 1.0)),
}
SLO_WINDOW: Final = "30d"

# Every window an alert reads, shortest first.
RECORDING_WINDOWS: Final[tuple[str, ...]] = ("5m", "30m", "1h", "2h", "6h", "1d", "3d")

# A label name Prometheus accepts; names starting "__" are reserved for internal use.
LABEL_NAME_RE: Final = re.compile(r"^[a-zA-Z_][a-zA-Z0-9_]*$")
# The SLO name goes into group and alert names and into a PromQL label matcher.
SLO_NAME_RE: Final = re.compile(r"^[a-zA-Z_][a-zA-Z0-9_-]*$")
# Labels the rules set themselves, and the two keys that choose a severity.
RESERVED_LABELS: Final = frozenset({"slo", "window", "severity"})
SEVERITY_KEYS: Final = {"page": "severity_page", "ticket": "severity_ticket"}
OBJECTIVE_MAX: Final = 100
PROMTOOL_TIMEOUT_S: Final = 60


def _empty_str_dict() -> dict[str, str]:
    """Typed factory for `Slo.labels`."""
    return {}


@dataclass(frozen=True, slots=True)
class Slo:
    """One SLO spec."""

    name: str
    description: str
    objective: float
    sli: str
    labels: dict[str, str] = field(default_factory=_empty_str_dict)


class SpecError(ValueError):
    """A spec the script cannot turn into rules."""


def _require_str(body: dict[str, object], key: str, where: str) -> str:
    value = body.get(key)
    if not isinstance(value, str) or not value:
        msg = f"{where}: '{key}' must be a non-empty string"
        raise SpecError(msg)
    return value


def _parse_objective(body: dict[str, object], where: str) -> float:
    raw = body.get("objective")
    if isinstance(raw, bool) or not isinstance(raw, int | float):
        msg = f"{where}: 'objective' must be a number (e.g. 99.9)"
        raise SpecError(msg)
    objective = float(raw)
    if not 0 < objective < OBJECTIVE_MAX:
        msg = f"{where}: objective must be in (0, 100), got {objective}"
        raise SpecError(msg)
    return objective


def _parse_labels(body: dict[str, object], where: str) -> dict[str, str]:
    raw = body.get("labels", {})
    if not isinstance(raw, dict):
        msg = f"{where}: 'labels' must be a TOML table"
        raise SpecError(msg)
    labels: dict[str, str] = {}
    for key, value in cast("dict[str, object]", raw).items():
        if not LABEL_NAME_RE.match(key) or key.startswith("__"):
            msg = f"{where}: {key!r} is not a usable Prometheus label name"
            raise SpecError(msg)
        if key in RESERVED_LABELS:
            msg = f"{where}: the rules set the label {key!r} themselves (use severity_page/ticket)"
            raise SpecError(msg)
        if not isinstance(value, str):
            msg = f"{where}: label {key!r} must be a string, got {value!r}"
            raise SpecError(msg)
        labels[key] = value
    return labels


def _parse_slo(idx: int, entry: object) -> Slo:
    if not isinstance(entry, dict):
        msg = f"[[slo]] #{idx} must be a TOML table"
        raise SpecError(msg)
    body = cast("dict[str, object]", entry)
    name = _require_str(body, "name", f"[[slo]] #{idx}")
    where = f"[[slo]] {name}"
    if not SLO_NAME_RE.match(name):
        msg = f"{where}: name must be letters, digits, '_' and '-', starting with a letter"
        raise SpecError(msg)
    slo_window = str(body.get("slo_window") or SLO_WINDOW)
    if slo_window != SLO_WINDOW:
        msg = f"{where}: slo_window must be {SLO_WINDOW}: the burn-rate tiers are for 30 days"
        raise SpecError(msg)
    sli = _require_str(body, "sli", where)
    if "%WINDOW%" not in sli:
        msg = f"{where}: 'sli' must contain the literal '%WINDOW%'"
        raise SpecError(msg)
    return Slo(
        name=name,
        description=str(body.get("description") or name),
        objective=_parse_objective(body, where),
        sli=sli.strip(),
        labels=_parse_labels(body, where),
    )


def _parse_spec(text: str) -> list[Slo]:
    """Parse a TOML SLO spec into `Slo`s, refusing anything the rules cannot carry."""
    raw_list = tomllib.loads(text).get("slo")
    if not isinstance(raw_list, list) or not raw_list:
        msg = "spec must contain at least one [[slo]] table"
        raise SpecError(msg)
    slos = [_parse_slo(idx, entry) for idx, entry in enumerate(cast("list[object]", raw_list))]
    seen: set[str] = set()
    for slo in slos:
        if slo.name in seen:
            # Prometheus: a rule group's name "Must be unique within a file."
            msg = f"[[slo]] {slo.name}: duplicate name"
            raise SpecError(msg)
        seen.add(slo.name)
    return slos


def _q(text: str) -> str:
    """`text` as a YAML double-quoted scalar: JSON's string syntax is valid YAML."""
    return json.dumps(text)


def _indent(text: str, prefix: str) -> str:
    """Indent every non-blank line of `text` by `prefix`."""
    return "\n".join(prefix + line if line.strip() else "" for line in text.splitlines())


def _error_budget(objective: float) -> str:
    """`1 - objective/100` in plain decimal digits, exact for the objective as written."""
    budget = (Decimal(OBJECTIVE_MAX) - Decimal(repr(objective))) / Decimal(OBJECTIVE_MAX)
    return format(budget.normalize(), "f")


def _render_recording_rules(slo: Slo) -> list[str]:
    """One recording rule per window."""
    return [
        "\n".join(
            [
                f"- record: slo:sli_error:ratio_rate{window}",
                f"  labels: {{slo: {_q(slo.name)}, window: {_q(window)}}}",
                "  expr: |",
                _indent(slo.sli.replace("%WINDOW%", window), "    "),
            ]
        )
        for window in RECORDING_WINDOWS
    ]


def _side(slo: Slo, window: str, burn_rate: float, budget: str) -> str:
    return (
        f'max(slo:sli_error:ratio_rate{window}{{slo="{slo.name}"}} '
        f"> ({burn_rate:g} * {budget})) without (window)"
    )


def _alert_expr(slo: Slo, tiers: tuple[Tier, ...]) -> str:
    """The tiers' `and` pairs joined by `or`, as the Workbook writes them."""
    budget = _error_budget(slo.objective)
    branches = [
        "(\n"
        f"  {_side(slo, t.long_window, t.burn_rate, budget)}\n"
        "and\n"
        f"  {_side(slo, t.short_window, t.burn_rate, budget)}\n"
        ")"
        for t in tiers
    ]
    return "\nor\n".join(branches)


def _render_alert_rules(slo: Slo) -> list[str]:
    """One alert per severity, page and ticket."""
    out: list[str] = []
    user_labels = {k: v for k, v in slo.labels.items() if k not in SEVERITY_KEYS.values()}
    for kind, tiers in SEVERITY_TIERS.items():
        labels = {**user_labels, "slo": slo.name}
        labels["severity"] = slo.labels.get(SEVERITY_KEYS[kind]) or kind
        windows = ", ".join(
            f"{t.burn_rate:g}x over {t.long_window}/{t.short_window}" for t in tiers
        )
        summary = f"SLO error budget burn ({kind}) for {slo.name}"
        description = f"{slo.description}; error budget burning at {windows}."
        block = [
            f"- alert: SLO_BurnRate_{slo.name.replace('-', '_')}_{kind}",
            "  expr: |",
            _indent(_alert_expr(slo, tiers), "    "),
            "  labels:",
            *(f"    {k}: {_q(v)}" for k, v in sorted(labels.items())),
            "  annotations:",
            f"    summary: {_q(summary)}",
            f"    description: {_q(description)}",
        ]
        out.append("\n".join(block))
    return out


def _render_rule_file(slos: list[Slo]) -> str:
    """A complete Prometheus rule file."""
    out_lines: list[str] = [
        "# Generated by utilifex/scripts/monitoring/alert-rule-gen.py",
        "groups:",
    ]
    for slo in slos:
        for suffix, blocks in (
            ("recordings", _render_recording_rules(slo)),
            ("alerts", _render_alert_rules(slo)),
        ):
            out_lines += [f"- name: slo_{slo.name}_{suffix}", "  interval: 30s", "  rules:"]
            out_lines += [_indent(block, "  ") for block in blocks]
    return "\n".join(out_lines) + "\n"


def _promtool_check(rule_file: Path) -> str | None:
    """Run `promtool check rules`; None when it accepts the file, else why not.

    Prometheus documents its statuses: valid input "exits with a 0 return status";
    otherwise "it prints an error message to standard error and exits with a 1 return
    status". Any other status, a timeout or a failure to start, is not a verdict.
    """
    promtool = shutil.which("promtool")
    if promtool is None:
        return "--validate needs promtool, which is not on PATH"
    try:
        proc = subprocess.run(  # noqa: S603 - argv list, no shell
            [promtool, "check", "rules", str(rule_file)],
            check=False,
            capture_output=True,
            text=True,
            timeout=PROMTOOL_TIMEOUT_S,
        )
    except subprocess.TimeoutExpired:
        return f"promtool check rules did not finish within {PROMTOOL_TIMEOUT_S}s"
    except OSError as e:
        return f"could not run promtool: {e}"
    detail = (proc.stderr or proc.stdout).strip()[:500]
    if proc.returncode == 0:
        return None
    if proc.returncode == 1:
        return f"promtool check rules rejected the rules: {detail}"
    return f"promtool check rules exited {proc.returncode}: {detail}"


def _write_atomically(path: Path, body: str) -> None:
    """Write `body` to `path`, whole or not at all, creating its directory."""
    path.parent.mkdir(parents=True, exist_ok=True)
    with replace_on_success(path) as handle:
        handle.write(body)


def _validate(body: str, report: Report, json_report: Path | None) -> None:
    """Check `body` with promtool from a temporary file; end the run if it is refused."""
    with tempfile.TemporaryDirectory(prefix="alert-rule-gen.") as tmp_dir:
        candidate = Path(tmp_dir) / "rules.yml"
        candidate.write_text(body, encoding="utf-8")
        problem = _promtool_check(candidate)
    if problem is not None:
        fail(report, problem, json_report=json_report)
    logger.info("promtool check rules: ok")
    report.set_count("validated", 1)


def _load_slos(spec: Path, report: Report, json_report: Path | None) -> list[Slo]:
    try:
        text = spec.read_text(encoding="utf-8")
    except OSError as e:
        fail(report, f"could not read spec {spec}: {e}", json_report=json_report)
    try:
        return _parse_spec(text)
    except (tomllib.TOMLDecodeError, SpecError) as e:
        fail(report, f"could not parse spec: {e}", json_report=json_report)


@app.callback(invoke_without_command=True)
def main(  # pyright: ignore[reportUnusedFunction] -- Typer registers it through the decorator
    ctx: typer.Context,
    spec: Annotated[
        Path,
        typer.Option("--spec", "-s", help="TOML SLO spec file."),
    ] = Path("slos.toml"),
    output: Annotated[
        str,
        typer.Option("--output", "-o", help="Output rule file path; '-' writes to stdout."),
    ] = "-",
    validate: Annotated[
        bool,
        typer.Option(
            "--validate/--no-validate",
            help="Check the rules with `promtool check rules` before writing them.",
        ),
    ] = False,
    dry_run: DryRun = False,
    json_report: JsonReport = None,
    log_level: LogLevel = "INFO",
    show_version: ShowVersion = False,
) -> None:
    """Generate multi-window burn-rate SLO alerts for Prometheus."""
    del show_version
    prepare_context(
        ctx,
        name="alert-rule-gen",
        category="monitoring",
        dry_run=dry_run,
        json_report=json_report,
        log_level=log_level,
    )
    cli = get_context(ctx)
    report = Report.start("alert-rule-gen", "monitoring")
    report.set_param("spec", str(spec))
    report.set_param("output", output)
    report.set_param("validate", validate)
    report.set_param("dry_run", cli.dry_run)

    slos = _load_slos(spec, report, cli.json_report)
    report.set_count("slos", len(slos))
    body = _render_rule_file(slos)

    if cli.dry_run:
        logger.info("DRY-RUN: would write %d-byte rule file with %d SLO(s)", len(body), len(slos))
        finalize_report(report, "dry-run", 0, json_report=cli.json_report)
        return
    # A file --output is written last: one that could not be written is refused before the
    # check runs (utilifex.files.check_destination). Its directory may not exist yet: it is
    # created when the file is written. "-" is standard output, the documented stream.
    target = Path(output)
    if output != "-" and target.parent.is_dir():
        try:
            check_destination(target)
        except OutputRefusedError as e:
            fail(report, str(e), json_report=cli.json_report)
    if validate:
        _validate(body, report, cli.json_report)

    if output == "-":
        utf8_stream(sys.stdout).write(body)
    else:
        try:
            _write_atomically(Path(output), body)
        except OSError as e:
            fail(report, f"could not write {output}: {e}", json_report=cli.json_report)
        logger.info("wrote %s (%d-byte rule file, %d SLO(s))", output, len(body), len(slos))
    report.set_count("bytes", len(body))
    finalize_report(report, "success", 0, json_report=cli.json_report)


if __name__ == "__main__":
    app()
