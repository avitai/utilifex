#!/usr/bin/env python3
r"""Purpose: create / list / expire Alertmanager silences via the v2 HTTP API.

Tags: alertmanager, prometheus, silence, maintenance, automation
Deps-Required:
Deps-Optional:
OS: both
Status: released

Pure-stdlib HTTP client for the Alertmanager v2 API. The three things
you actually want to script during a maintenance window:

  silence add    : POST /api/v2/silences with one or more matchers,
                    a duration, an author, and a comment.
  silence list   : GET /api/v2/silences (active by default).
  silence expire : DELETE /api/v2/silence/<id>.

The script is dry-run by default for `add` and `expire`; pass
`--apply` to actually mutate. `--dry-run` sends no request at all, from
any subcommand, `list` included, and wins over `--apply`. The universal
flags (`--dry-run`, `--json-report`, `--log-level`, `--version`) may
stand before the subcommand or among its options. `--dry-run` at either
place makes a dry run; for `--json-report` and `--log-level`, a value
given after the subcommand wins. Honors `ALERTMANAGER_URL` and
`ALERTMANAGER_AUTH=user:pass` env vars; the URL must be http or https.
A redirect of a GET is followed with the credentials only within the
same origin (another host, or another scheme or port except http to
https on the default ports, drops them); a redirect of a POST or a
DELETE is not followed and exits 2, since urllib would resend a POST as
a GET without its body.

Matchers split at the first operator, so `expr=up!=1` matches the label
`expr` against `up!=1`; whitespace around the name and the value is
dropped.

Exit codes: 0 done (or, without --apply, the request it would send was
built); 2 invalid arguments, an Alertmanager that does not answer, an
answer other than the API's 200, or an answer the script cannot read.

Examples:
  alertmanager-silence.py list --url http://am:9093
  alertmanager-silence.py add --url http://am:9093 \
      --matcher alertname=DiskNearFull --matcher region=eu-west-1 \
      --duration 2h --author ops --comment "planned disk growth" --apply
  alertmanager-silence.py expire --url http://am:9093 --id abc123 --apply

Reference: https://github.com/prometheus/alertmanager/blob/main/api/v2/openapi.yaml
"""

from __future__ import annotations

import http.client
import json
import os
import urllib.error
import urllib.parse
import urllib.request
from base64 import b64encode
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from http import HTTPStatus
from pathlib import Path
from typing import Annotated, Any, Final, cast

import typer

from utilifex.cli import (
    CliContext,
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
from utilifex.log import get_logger
from utilifex.redirects import credential_safe_opener
from utilifex.report import Report

logger = get_logger(__name__)

app = build_app(
    name="alertmanager-silence",
    category="monitoring",
    help_text="Manage Alertmanager silences via the v2 HTTP API.",
    subcommands=True,
)

HTTP_TIMEOUT_S: Final = 15
DURATION_UNITS: Final = {"s": "seconds", "m": "minutes", "h": "hours", "d": "days"}
# The operators of an Alertmanager matcher. The split is at the first one in the
# text (the longest at that position), so `expr=up!=1` is `expr`, `=`, `up!=1`.
MATCHER_OPERATORS: Final = ("=", "!=", "=~", "!~")
URL_SCHEMES: Final = frozenset({"http", "https"})
ERROR_BODY_CHARS: Final = 300
# Redirects keep the Basic credentials within their origin, and only a GET is redirected
# (utilifex.redirects): urllib's own handler sends Authorization to any host a redirect names.
_OPENER: Final = credential_safe_opener()


class AlertmanagerError(Exception):
    """A request that got no HTTP answer: unreachable, refused, timed out."""


@dataclass(frozen=True, slots=True)
class Target:
    """The Alertmanager to talk to and the Authorization header to send."""

    url: str
    auth_header: str | None


def _parse_duration(raw: str) -> timedelta:
    """Accept '30m', '2h', '1d', '900s': a positive whole number and one unit."""
    text = raw.strip()
    number, unit = text[:-1], text[-1:]
    if unit not in DURATION_UNITS or not number.isdigit() or int(number) <= 0:
        msg = f"duration must be a positive Ns/Nm/Nh/Nd, got: {raw!r}"
        raise ValueError(msg)
    try:
        return timedelta(**{DURATION_UNITS[unit]: int(number)})
    except OverflowError as e:
        msg = f"duration {raw!r} is longer than a timedelta can hold"
        raise ValueError(msg) from e


def _parse_matcher(raw: str) -> dict[str, object]:
    """Parse NAME=VALUE, NAME!=VALUE, NAME=~REGEX or NAME!~REGEX into a v2 matcher."""
    try:
        name, operator, value = split_condition(raw, MATCHER_OPERATORS)
    except ValueError as e:
        msg = f"matcher must be NAME(=|!=|=~|!~)VALUE: {e}"
        raise ValueError(msg) from e
    return {
        "name": name,
        "value": value,
        "isRegex": operator in {"=~", "!~"},
        "isEqual": operator in {"=", "=~"},
    }


def _build_auth_header(user_pass: str | None) -> str | None:
    """A Basic Auth header for `user:pass`, or None for anonymous access."""
    if not user_pass:
        return None
    if ":" not in user_pass:
        msg = "--user (or ALERTMANAGER_AUTH) must be user:pass"
        raise ValueError(msg)
    return "Basic " + b64encode(user_pass.encode("utf-8")).decode("ascii")


def _check_url(url: str) -> str:
    """`url` without a trailing slash, if it is an http or https URL with a host."""
    parts = urllib.parse.urlsplit(url)
    if parts.scheme not in URL_SCHEMES or not parts.netloc:
        msg = f"--url must be an http:// or https:// URL with a host, got: {url!r}"
        raise ValueError(msg)
    return url.rstrip("/")


def _silence_state(s: dict[str, Any]) -> str:
    """Extract status.state from a silence dict, defaulting to '?'."""
    status_raw = s.get("status")
    if not isinstance(status_raw, dict):
        return "?"
    state_obj: Any = cast("dict[str, Any]", status_raw).get("state")
    return str(state_obj) if state_obj else "?"


def _request(
    method: str,
    url: str,
    auth_header: str | None,
    body: bytes | None = None,
) -> tuple[int, bytes]:
    """Send one request; (status, body) for any HTTP answer, AlertmanagerError for none."""
    headers: dict[str, str] = {"User-Agent": "utilifex-alertmanager-silence"}
    if auth_header:
        headers["Authorization"] = auth_header
    if body is not None:
        headers["Content-Type"] = "application/json"
    # The scheme is http or https (_check_url), so urlopen opens no file: URL.
    req = urllib.request.Request(url, method=method, headers=headers, data=body)  # noqa: S310  # nosec B310
    try:
        # The same checked http or https request as above, and the opener follows a redirect
        # only to http or https: no file: URL is opened.
        with _OPENER.open(req, timeout=HTTP_TIMEOUT_S) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as e:
        with e:
            return e.code, e.read()
    except (urllib.error.URLError, OSError, http.client.HTTPException) as e:
        msg = f"{method} {url}: no answer from Alertmanager: {e}"
        raise AlertmanagerError(msg) from e


def _call(
    target: Target,
    method: str,
    path: str,
    expected: HTTPStatus,
    report: Report,
    json_report: Path | None,
    body: bytes | None = None,
) -> bytes:
    """`_request` against `target`; anything but `expected` ends the run with exit 2."""
    try:
        status, resp = _request(method, f"{target.url}{path}", target.auth_header, body)
    except AlertmanagerError as e:
        fail(report, str(e), json_report=json_report)
    if status != expected:
        text = resp[:ERROR_BODY_CHARS].decode("utf-8", "replace")
        fail(report, f"{method} {path}: HTTP {status}: {text}", json_report=json_report)
    return resp


def _build_silence_payload(
    matchers: list[str],
    duration: str,
    author: str,
    comment: str,
) -> dict[str, object]:
    """Build the JSON body for POST /api/v2/silences."""
    delta = _parse_duration(duration)
    starts_at = datetime.now(UTC)
    try:
        ends_at = starts_at + delta
    except OverflowError as e:
        msg = f"duration {duration!r} ends after the year 9999, the last a timestamp can name"
        raise ValueError(msg) from e
    return {
        "matchers": [_parse_matcher(m) for m in matchers],
        "startsAt": starts_at.strftime("%Y-%m-%dT%H:%M:%S.%fZ"),
        "endsAt": ends_at.strftime("%Y-%m-%dT%H:%M:%S.%fZ"),
        "createdBy": author,
        "comment": comment,
    }


def _decode_json(raw: bytes) -> object:
    """`raw` as JSON; ValueError (UnicodeDecodeError or JSONDecodeError) when it is not."""
    return cast("object", json.loads(raw.decode("utf-8")))


@app.callback()
def main(  # pyright: ignore[reportUnusedFunction] -- Typer registers it through the decorator
    ctx: typer.Context,
    dry_run: DryRun = False,
    json_report: JsonReport = None,
    log_level: LogLevel = "INFO",
    show_version: ShowVersion = False,
) -> None:
    """Manage Alertmanager silences via the v2 HTTP API."""
    del show_version
    # Only kept here: the subcommand merges them with its own and calls prepare_context once,
    # since each call of it adds a log handler.
    ctx.obj = CliContext(
        name="alertmanager-silence",
        category="monitoring",
        dry_run=dry_run,
        json_report=json_report,
        log_level=log_level,
    )


add_app = typer.Typer(help="Create a new silence.")
list_app = typer.Typer(help="List every silence Alertmanager returns, with its state.")
expire_app = typer.Typer(help="Expire a silence by id.")
app.add_typer(add_app, name="add")
app.add_typer(list_app, name="list")
app.add_typer(expire_app, name="expire")

UrlOption = Annotated[
    str,
    typer.Option("--url", help="Alertmanager base URL (or set ALERTMANAGER_URL)."),
]
UserOption = Annotated[
    str | None,
    typer.Option("--user", help="Basic auth user:pass (or ALERTMANAGER_AUTH env var)."),
]


def _shared_setup(
    ctx: typer.Context,
    cli_dry_run: bool,
    json_report: Path | None,
    log_level: str,
) -> tuple[Report, bool, Path | None]:
    """Boilerplate for all three subcommands: the universal flags of both levels, merged."""
    outer = ctx.parent.obj if ctx.parent is not None else None
    if isinstance(outer, CliContext):
        cli_dry_run = cli_dry_run or outer.dry_run
        json_report = json_report or outer.json_report
        source = ctx.get_parameter_source("log_level")
        if source is None or source.name == "DEFAULT":
            log_level = outer.log_level
    prepare_context(
        ctx,
        name="alertmanager-silence",
        category="monitoring",
        dry_run=cli_dry_run,
        json_report=json_report,
        log_level=log_level,
    )
    cli = get_context(ctx)
    report = Report.start("alertmanager-silence", "monitoring")
    return report, cli.dry_run, cli.json_report


def _resolve_target(url: str, user: str | None, report: Report, json_report: Path | None) -> Target:
    """The --url (or ALERTMANAGER_URL) and --user (or ALERTMANAGER_AUTH), checked."""
    resolved = url or os.environ.get("ALERTMANAGER_URL", "")
    if not resolved:
        fail(report, "--url is required (or set ALERTMANAGER_URL)", json_report=json_report)
    report.set_param("url", resolved)
    try:
        return Target(
            url=_check_url(resolved),
            auth_header=_build_auth_header(user or os.environ.get("ALERTMANAGER_AUTH")),
        )
    except ValueError as e:
        fail(report, str(e), json_report=json_report)


def _silence_id(resp: bytes) -> str:
    """The `silenceID` of a postSilences answer, or "" when it has none."""
    try:
        decoded = _decode_json(resp)
    except ValueError:
        return ""
    if not isinstance(decoded, dict):
        return ""
    value = cast("dict[str, object]", decoded).get("silenceID")
    return value if isinstance(value, str) else ""


@add_app.callback(invoke_without_command=True)
def add_cmd(  # pyright: ignore[reportUnusedFunction] -- Typer registers it through the decorator
    ctx: typer.Context,
    url: UrlOption = "",
    matcher: Annotated[
        list[str],
        typer.Option(
            "--matcher",
            help="Repeatable: NAME=VALUE, NAME!=VALUE, NAME=~REGEX, NAME!~REGEX.",
        ),
    ] = [],  # noqa: B006 - typer treats this as the option default; never mutated
    duration: Annotated[
        str,
        typer.Option("--duration", help="Silence duration (e.g. 30m, 2h, 1d)."),
    ] = "1h",
    author: Annotated[str, typer.Option("--author", help="Silence author.")] = "utilifex",
    comment: Annotated[
        str,
        typer.Option("--comment", help="Required comment explaining the silence."),
    ] = "",
    user: UserOption = None,
    apply_changes: Annotated[
        bool,
        typer.Option("--apply/--no-apply", help="Actually create (default: dry-run)."),
    ] = False,
    dry_run: DryRun = False,
    json_report: JsonReport = None,
    log_level: LogLevel = "INFO",
    show_version: ShowVersion = False,
) -> None:
    """Create a new silence."""
    del show_version
    report, cli_dry_run, jsr = _shared_setup(ctx, dry_run, json_report, log_level)
    report.set_param("subcommand", "add")
    target = _resolve_target(url, user, report, jsr)
    if not comment:
        fail(report, "--comment is required (silences without rationale rot)", json_report=jsr)
    if not matcher:
        fail(
            report, "at least one --matcher is required (e.g. alertname=DiskFull)", json_report=jsr
        )
    try:
        payload = _build_silence_payload(matcher, duration, author, comment)
    except ValueError as e:
        fail(report, str(e), json_report=jsr)
    report.set_param("matchers", str(len(matcher)))
    report.set_param("duration", duration)
    report.set_param("author", author)
    report.set_param("apply", apply_changes)
    if cli_dry_run or not apply_changes:
        logger.info(
            "DRY-RUN: would POST silence (%d matcher(s), duration=%s, author=%s)",
            len(matcher),
            duration,
            author,
        )
        report.set_count("would_create", 1)
        finalize_report(report, "dry-run", 0, json_report=jsr)
        return
    body = json.dumps(payload).encode("utf-8")
    resp = _call(target, "POST", "/api/v2/silences", HTTPStatus.OK, report, jsr, body)
    silence_id = _silence_id(resp)
    if not silence_id:
        # The openapi spec answers 200 with {"silenceID": ...}; without it the run
        # cannot say which silence it made.
        text = resp[:ERROR_BODY_CHARS].decode("utf-8", "replace")
        fail(report, f"HTTP 200 but no silenceID in the answer: {text!r}", json_report=jsr)
    logger.info("created silence id=%s", silence_id)
    report.set_count("created", 1)
    report.set_param("silence_id", silence_id)
    finalize_report(report, "success", 0, json_report=jsr)


def _log_silences(decoded: object, report: Report, json_report: Path | None) -> None:
    """Log each silence of a getSilences answer and count them; refuse any other shape."""
    if not isinstance(decoded, list):
        fail(report, "GET /api/v2/silences: the answer is not a list", json_report=json_report)
    items = cast("list[object]", decoded)
    active = 0
    for raw in items:
        if not isinstance(raw, dict):
            fail(report, f"GET /api/v2/silences: not a silence: {raw!r}", json_report=json_report)
        silence = cast("dict[str, Any]", raw)
        state = _silence_state(silence)
        active += state == "active"
        logger.info(
            "%s [%s] ends=%s: %s",
            silence.get("id") or "?",
            state,
            silence.get("endsAt") or "?",
            str(silence.get("comment") or "")[:120],
        )
    report.set_count("total", len(items))
    report.set_count("active", active)


@list_app.callback(invoke_without_command=True)
def list_cmd(  # pyright: ignore[reportUnusedFunction] -- Typer registers it through the decorator
    ctx: typer.Context,
    url: UrlOption = "",
    user: UserOption = None,
    dry_run: DryRun = False,
    json_report: JsonReport = None,
    log_level: LogLevel = "INFO",
    show_version: ShowVersion = False,
) -> None:
    """List every silence Alertmanager returns, with its state (read-only)."""
    del show_version
    report, cli_dry_run, jsr = _shared_setup(ctx, dry_run, json_report, log_level)
    report.set_param("subcommand", "list")
    target = _resolve_target(url, user, report, jsr)
    if cli_dry_run:
        logger.info("DRY-RUN: would GET %s/api/v2/silences", target.url)
        finalize_report(report, "dry-run", 0, json_report=jsr)
        return
    resp = _call(target, "GET", "/api/v2/silences", HTTPStatus.OK, report, jsr)
    try:
        decoded = _decode_json(resp)
    except ValueError as e:
        fail(report, f"could not decode the silences answer: {e}", json_report=jsr)
    _log_silences(decoded, report, jsr)
    finalize_report(report, "success", 0, json_report=jsr)


@expire_app.callback(invoke_without_command=True)
def expire_cmd(  # pyright: ignore[reportUnusedFunction] -- Typer registers it through the decorator
    ctx: typer.Context,
    url: UrlOption = "",
    silence_id: Annotated[
        str,
        typer.Option("--id", help="Silence ID to expire."),
    ] = "",
    user: UserOption = None,
    apply_changes: Annotated[
        bool,
        typer.Option("--apply/--no-apply", help="Actually expire (default: dry-run)."),
    ] = False,
    dry_run: DryRun = False,
    json_report: JsonReport = None,
    log_level: LogLevel = "INFO",
    show_version: ShowVersion = False,
) -> None:
    """Expire a silence by id."""
    del show_version
    report, cli_dry_run, jsr = _shared_setup(ctx, dry_run, json_report, log_level)
    report.set_param("subcommand", "expire")
    target = _resolve_target(url, user, report, jsr)
    if not silence_id:
        fail(report, "--id is required for 'expire'", json_report=jsr)
    report.set_param("silence_id", silence_id)
    report.set_param("apply", apply_changes)
    if cli_dry_run or not apply_changes:
        logger.info("DRY-RUN: would DELETE silence id=%s", silence_id)
        report.set_count("would_expire", 1)
        finalize_report(report, "dry-run", 0, json_report=jsr)
        return
    # safe="" quotes "/" too, so the id stays one path segment.
    path = f"/api/v2/silence/{urllib.parse.quote(silence_id, safe='')}"
    _call(target, "DELETE", path, HTTPStatus.OK, report, jsr)
    logger.info("expired silence id=%s", silence_id)
    report.set_count("expired", 1)
    finalize_report(report, "success", 0, json_report=jsr)


if __name__ == "__main__":
    app()
