#!/usr/bin/env python3
"""Purpose: audit a docker image's layers for size and waste patterns.

Tags: docker, layers, size, optimization
Deps-Required: docker
Deps-Optional:
OS: both
Status: held
Held-Reason: common forms of the package commands it seeks, such as `npm ci`, are missed.

Reads `docker history --no-trunc --human=false` for an image, reports the top-N
largest layers, and lists the layers whose build command matches a well-known waste
pattern:

  - apt-get update / install without `rm -rf /var/lib/apt/lists/*`
  - npm install / yarn install without cache prune
  - pip install without --no-cache-dir
  - chmod -R or chown -R on a layer (forces full layer rewrite)
  - secret-shaped strings (BEGIN ... PRIVATE KEY, AWS_SECRET)
  - a COPY or ADD of a `.cache`, `__pycache__` or `.git` path (a RUN that removes one,
    such as `rm -rf ~/.cache`, is a cleanup and is not reported)

The patterns read the command text only: a cache created inside a RUN by another tool,
or a `.git` inside a copied directory, is not seen.

Output: schema-v1 JSON report + a human-readable table on the log.
Exit status: 0 no finding (or `--fail-on never`); 1 findings; 2 docker is missing,
`docker history` failed, or its output could not be read.

Examples:
  image-size-auditor.py --image nginx:1.25
  image-size-auditor.py --image myorg/api:v1.2.3 --top 5 --json-report=audit.json
  image-size-auditor.py --image myorg/api:v1.2.3 --fail-on suspect
"""

from __future__ import annotations

import json
import re
import shutil
import subprocess
from dataclasses import dataclass, field
from typing import Annotated, Final, Literal, cast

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
    name="image-size-auditor",
    category="docker",
    help_text="Audit a docker image's layers for size and waste patterns.",
)

DEFAULT_TOP: Final = 10
KIB: Final = 1024.0
DEFAULT_TIMEOUT_S: Final = 30
FAIL_ON_CHOICES: Final = ("suspect", "never")

SUSPECT_PATTERNS: Final[tuple[tuple[str, re.Pattern[str]], ...]] = (
    (
        "apt-cache-not-cleaned",
        re.compile(r"apt-get\s+(?:update|install)(?!.*rm\s+-rf\s+/var/lib/apt/lists)"),
    ),
    ("npm-cache-not-pruned", re.compile(r"npm\s+install(?!.*cache\s+clean)")),
    ("yarn-cache-not-cleaned", re.compile(r"yarn\s+install(?!.*cache\s+clean)")),
    ("pip-cache-not-disabled", re.compile(r"pip\s+install(?!.*--no-cache-dir)")),
    ("chmod-recursive", re.compile(r"chmod\s+-R")),
    ("chown-recursive", re.compile(r"chown\s+-R")),
    ("secret-private-key", re.compile(r"(?:BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY|AWS_SECRET)")),
    ("dotcache-copied", re.compile(r"\b(?:COPY|ADD)\b.*\.cache(?:/|\s|$)")),
    ("pycache-copied", re.compile(r"\b(?:COPY|ADD)\b.*__pycache__")),
    ("dotgit-copied", re.compile(r"\b(?:COPY|ADD)\b.*(?:\s|/)\.git(?:/|\s|$)")),
)


@dataclass(frozen=True, slots=True)
class Layer:
    """One row from `docker history`."""

    index: int
    layer_id: str
    size_bytes: int
    created_by: str


@dataclass(slots=True)
class Finding:
    """One suspect-pattern hit."""

    layer_index: int
    pattern: str
    sample: str
    size_bytes: int


def _empty_findings() -> list[Finding]:
    """Typed factory for `AuditResult.findings`."""
    return []


@dataclass(slots=True)
class AuditResult:
    """Summary of an audit run."""

    image: str
    total_bytes: int
    layer_count: int
    layers: list[Layer]
    findings: list[Finding] = field(default_factory=_empty_findings)


def _bytes_to_h(n: int) -> str:
    """Convert bytes to a short human-readable string."""
    units = ("B", "KB", "MB", "GB", "TB")
    size = float(n)
    for unit in units:
        if size < KIB:
            return f"{size:.1f}{unit}"
        size /= KIB
    return f"{size:.1f}PB"


class HistoryError(Exception):
    """`docker history` could not be run or its output could not be read."""


def _docker_history(image: str, timeout_s: int) -> list[Layer]:
    """Invoke `docker history` and return parsed layer rows."""
    if shutil.which("docker") is None:
        raise HistoryError("docker is not installed")
    cmd = [
        "docker",
        "history",
        "--no-trunc",
        # Exact byte counts: the human format rounds and uses units of 1000.
        "--human=false",
        "--format",
        "{{json .}}",
        # docker parses flags with pflag: "Flag parsing stops after the terminator '--'", so an
        # image named like a flag is still the image.
        "--",
        image,
    ]
    try:
        proc = subprocess.run(  # noqa: S603 - argv list, no shell
            cmd,
            check=False,
            capture_output=True,
            text=True,
            timeout=timeout_s,
        )
    except subprocess.TimeoutExpired as e:
        raise HistoryError(f"docker history timed out after {timeout_s}s") from e
    if proc.returncode != 0:
        msg = f"docker history failed (exit {proc.returncode}): {proc.stderr.strip()}"
        raise HistoryError(msg)
    layers = [_parse_row(line) for line in proc.stdout.splitlines() if line.strip()]
    if not layers:
        raise HistoryError(f"docker history printed no layer for {image}")
    return [
        Layer(index=i, layer_id=row.layer_id, size_bytes=row.size_bytes, created_by=row.created_by)
        for i, row in enumerate(layers)
    ]


def _parse_row(line: str) -> Layer:
    """One `{{json .}}` row; with --human=false its Size is a whole number of bytes."""
    try:
        row: object = json.loads(line)
    except json.JSONDecodeError as e:
        raise HistoryError(f"docker history printed a line that is not JSON: {line[:120]!r}") from e
    if not isinstance(row, dict):
        raise HistoryError(f"docker history printed a row that is not an object: {line[:120]!r}")
    fields = cast("dict[str, object]", row)
    size = fields.get("Size")
    if not isinstance(size, str) or not size.isdigit():
        raise HistoryError(f"docker history printed a size that is not whole bytes: {size!r}")
    return Layer(
        index=0,
        layer_id=str(fields.get("ID", "<missing>")),
        size_bytes=int(size),
        created_by=str(fields.get("CreatedBy", "")),
    )


def _scan_findings(layers: list[Layer]) -> list[Finding]:
    """Walk layers; emit Finding for any matching SUSPECT_PATTERN."""
    out: list[Finding] = []
    for layer in layers:
        for name, pattern in SUSPECT_PATTERNS:
            if pattern.search(layer.created_by):
                out.append(
                    Finding(
                        layer_index=layer.index,
                        pattern=name,
                        sample=layer.created_by[:200],
                        size_bytes=layer.size_bytes,
                    )
                )
    return out


def _audit(image: str, timeout_s: int) -> AuditResult:
    """Run a full audit on `image`."""
    layers = _docker_history(image, timeout_s)
    total = sum(layer.size_bytes for layer in layers)
    findings = _scan_findings(layers)
    return AuditResult(
        image=image,
        total_bytes=total,
        layer_count=len(layers),
        layers=layers,
        findings=findings,
    )


def _print_report(result: AuditResult, top_n: int) -> None:
    """Emit a human-readable report on stdout."""
    logger.info("image: %s", result.image)
    logger.info("total: %s across %d layers", _bytes_to_h(result.total_bytes), result.layer_count)
    sorted_layers = sorted(result.layers, key=lambda layer: -layer.size_bytes)[:top_n]
    logger.info("top %d layers:", top_n)
    for layer in sorted_layers:
        instr = layer.created_by[:80].replace("\t", " ")
        logger.info("  %5s  L%-3d  %s", _bytes_to_h(layer.size_bytes), layer.index, instr)
    if not result.findings:
        logger.info("findings: none")
        return
    logger.warning("findings: %d suspect pattern(s)", len(result.findings))
    for f in result.findings:
        logger.warning(
            "  L%-3d  %-26s  (%s)  %s",
            f.layer_index,
            f.pattern,
            _bytes_to_h(f.size_bytes),
            f.sample[:80],
        )


@app.callback(invoke_without_command=True)
def main(  # pyright: ignore[reportUnusedFunction] -- Typer registers it through the decorator
    ctx: typer.Context,
    image: Annotated[
        str,
        typer.Option("--image", help="Image reference (e.g. nginx:1.25, sha256:abc...)."),
    ] = "",
    top: Annotated[
        int,
        typer.Option("--top", help="How many largest layers to show.", min=1),
    ] = DEFAULT_TOP,
    fail_on: Annotated[
        str,
        typer.Option(
            "--fail-on",
            help="suspect|never: exit 1 when findings present (default: suspect).",
        ),
    ] = "suspect",
    timeout: Annotated[
        int,
        typer.Option(
            "--timeout", help="docker history timeout (seconds).", min=1, max=MAX_TIMEOUT_SECONDS
        ),
    ] = DEFAULT_TIMEOUT_S,
    dry_run: DryRun = False,
    json_report: JsonReport = None,
    log_level: LogLevel = "INFO",
    show_version: ShowVersion = False,
) -> None:
    """Audit a docker image's layers."""
    del show_version
    prepare_context(
        ctx,
        name="image-size-auditor",
        category="docker",
        dry_run=dry_run,
        json_report=json_report,
        log_level=log_level,
    )
    cli = get_context(ctx)
    report = Report.start("image-size-auditor", "docker")
    if not image:
        fail(report, "--image is required (e.g. --image nginx:1.25)", json_report=cli.json_report)
    if fail_on not in FAIL_ON_CHOICES:
        msg = f"--fail-on must be one of {'|'.join(FAIL_ON_CHOICES)}, got: {fail_on}"
        fail(report, msg, json_report=cli.json_report)
    report.set_param("image", image)
    report.set_param("top", top)
    report.set_param("fail_on", fail_on)
    report.set_param("timeout", timeout)
    report.set_param("dry_run", cli.dry_run)

    if cli.dry_run:
        logger.info("DRY-RUN: would audit %s (top=%d, fail_on=%s)", image, top, fail_on)
        finalize_report(report, "dry-run", 0, json_report=cli.json_report)
        return

    try:
        result = _audit(image, timeout)
    except HistoryError as e:
        fail(report, str(e), json_report=cli.json_report)

    _print_report(result, top)

    report.set_count("layer_count", result.layer_count)
    report.set_count("total_bytes", result.total_bytes)
    report.set_count("findings", len(result.findings))
    for f in result.findings:
        report.add_warning(f"L{f.layer_index} {f.pattern}: {f.sample[:120]}")

    rc = 0
    final_status: Literal["success", "failure"] = "success"
    if fail_on == "suspect" and result.findings:
        rc = 1
        final_status = "failure"
        report.add_error(f"{len(result.findings)} suspect pattern(s) found")
    finalize_report(report, final_status, rc, json_report=cli.json_report)
    if rc != 0:
        raise typer.Exit(code=rc)


if __name__ == "__main__":
    app()
