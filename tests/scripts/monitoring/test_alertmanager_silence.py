"""Tests for `scripts/monitoring/alertmanager-silence.py`, through its command line.

A local HTTP server stands in for Alertmanager. The statuses it answers with are
those of Alertmanager's API v2 (api/v2/openapi.yaml): `getSilences` "200: Get
silences response" with a `gettableSilences` array; `postSilences` "200: Create /
update silence response" with `silenceID`; `deleteSilence` "200: Delete silence
response" and "404: A silence with the specified ID was not found".
"""

from __future__ import annotations

import base64
import json
import socket
import threading
from collections.abc import Iterator
from dataclasses import dataclass, field
from datetime import datetime, timedelta
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, cast

import pytest

from script_runner import example_argvs, run_script
from utilifex import __version__

REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPT_PATH = REPO_ROOT / "scripts" / "monitoring" / "alertmanager-silence.py"
# The path Alertmanager's v2 API lists and creates silences at.
SILENCES = "/api/v2/silences"


@dataclass
class Recorded:
    """One request the fake Alertmanager received."""

    method: str
    path: str
    body: bytes
    authorization: str | None


def _empty_requests() -> list[Recorded]:
    return []


def _empty_responses() -> dict[str, tuple[int, bytes]]:
    return {}


def _empty_redirects() -> dict[str, str]:
    return {}


@dataclass
class FakeAlertmanager:
    """What the server answers per method, and what it was asked."""

    url: str
    responses: dict[str, tuple[int, bytes]] = field(default_factory=_empty_responses)
    requests: list[Recorded] = field(default_factory=_empty_requests)
    # A request for a path named here is answered 302 Found with the Location the test gives:
    # the header holds a value of the test's, never one the request sent.
    redirects: dict[str, str] = field(default_factory=_empty_redirects)


@pytest.fixture
def alertmanager() -> Iterator[FakeAlertmanager]:
    """A local server that records each request and answers from `responses`."""
    yield from _serve()


@pytest.fixture
def elsewhere() -> Iterator[FakeAlertmanager]:
    """A second server, on another port: another origin than `alertmanager`."""
    yield from _serve()


def _serve() -> Iterator[FakeAlertmanager]:
    """Run a fake Alertmanager on a free local port until the generator is closed."""
    fake = FakeAlertmanager(url="")

    class Handler(BaseHTTPRequestHandler):
        def _answer(self) -> None:
            length = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(length) if length else b""
            fake.requests.append(
                Recorded(self.command, self.path, body, self.headers.get("Authorization"))
            )
            location = fake.redirects.get(self.path)
            if location is not None:
                self.send_response(302)
                self.send_header("Location", location)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            status, payload = fake.responses.get(self.command, (500, b"no response set"))
            self.send_response(status)
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        do_GET = _answer  # noqa: N815 - the names http.server dispatches to
        do_POST = _answer  # noqa: N815
        do_DELETE = _answer  # noqa: N815

        def log_message(self, format: str, *args: object) -> None:  # noqa: A002 - base signature
            del format, args

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    fake.url = f"http://127.0.0.1:{server.server_address[1]}"
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        yield fake
    finally:
        server.shutdown()
        server.server_close()


def _closed_port_url() -> str:
    """A URL on a port nothing listens on: the connection is refused."""
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    return f"http://127.0.0.1:{port}"


def _run(tmp_path: Path, *args: str) -> tuple[int, str, dict[str, Any]]:
    report = tmp_path / "r.json"
    result = run_script(SCRIPT_PATH, *args, "--json-report", str(report))
    payload = cast("dict[str, Any]", json.loads(report.read_text(encoding="utf-8")))
    return result.returncode, result.stderr, payload


def _add(url: str, *extra: str) -> list[str]:
    return ["add", "--url", url, "--comment", "planned", "--matcher", "alertname=Disk", *extra]


def test_add_apply_posts_the_silence(tmp_path: Path, alertmanager: FakeAlertmanager) -> None:
    alertmanager.responses["POST"] = (200, b'{"silenceID": "abc-123"}')
    rc, err, payload = _run(
        tmp_path,
        *_add(alertmanager.url, "--matcher", "expr=up!=1", "--matcher", " region =~ eu-.* "),
        "--matcher",
        "env!~dev|test",
        "--duration",
        "2h",
        "--author",
        "alice",
        "--user",
        "ops:secret",
        "--apply",
    )
    assert rc == 0, err
    assert payload["status"] == "success"
    assert payload["params"]["silence_id"] == "abc-123"
    [request] = alertmanager.requests
    assert (request.method, request.path) == ("POST", "/api/v2/silences")
    assert request.authorization == "Basic " + base64.b64encode(b"ops:secret").decode()
    body = json.loads(request.body)
    assert body["createdBy"] == "alice"
    assert body["comment"] == "planned"
    # The split is at the first operator; whitespace around name and value is dropped.
    assert body["matchers"] == [
        {"name": "alertname", "value": "Disk", "isRegex": False, "isEqual": True},
        {"name": "expr", "value": "up!=1", "isRegex": False, "isEqual": True},
        {"name": "region", "value": "eu-.*", "isRegex": True, "isEqual": True},
        {"name": "env", "value": "dev|test", "isRegex": True, "isEqual": False},
    ]
    starts = datetime.fromisoformat(body["startsAt"])
    ends = datetime.fromisoformat(body["endsAt"])
    assert ends - starts == timedelta(hours=2)


def test_add_without_apply_sends_nothing(tmp_path: Path, alertmanager: FakeAlertmanager) -> None:
    rc, err, payload = _run(tmp_path, *_add(alertmanager.url))
    assert rc == 0, err
    assert payload["status"] == "dry-run"
    assert payload["counts"]["would_create"] == 1
    assert alertmanager.requests == []


def test_add_requires_comment(tmp_path: Path) -> None:
    rc, _, payload = _run(
        tmp_path, "add", "--url", "http://am.local:9093", "--matcher", "alertname=Test"
    )
    assert rc == 2
    assert payload["status"] == "failure"


@pytest.mark.parametrize(
    "matcher",
    ["just-a-key", "=~value", "  =x"],
    ids=["no-operator", "empty-name-regex", "blank-name"],
)
def test_add_refuses_a_matcher_without_a_name_or_operator(
    tmp_path: Path, alertmanager: FakeAlertmanager, matcher: str
) -> None:
    rc, _, payload = _run(
        tmp_path,
        "add",
        "--url",
        alertmanager.url,
        "--comment",
        "c",
        "--matcher",
        matcher,
        "--apply",
    )
    assert rc == 2
    assert payload["status"] == "failure"
    assert alertmanager.requests == []


# The last two are past what a datetime can hold: 2^63 days raises OverflowError in timedelta,
# and 3000000 days in the addition that gives the end; neither may end in a traceback.
@pytest.mark.parametrize(
    "duration",
    ["forever", "0h", "-5m", "-1s", f"{2**31}d", f"{2**63}d", f"{2**64}s", "3000000d"],
)
def test_add_refuses_a_bad_duration(
    tmp_path: Path, alertmanager: FakeAlertmanager, duration: str
) -> None:
    rc, _, _ = _run(tmp_path, *_add(alertmanager.url, "--duration", duration, "--apply"))
    assert rc == 2
    assert alertmanager.requests == []


def test_add_refuses_a_user_without_a_colon(tmp_path: Path, alertmanager: FakeAlertmanager) -> None:
    """A --user that is not user:pass must not turn into an anonymous request."""
    rc, err, _ = _run(tmp_path, *_add(alertmanager.url, "--user", "malformed", "--apply"))
    assert rc == 2
    assert "user:pass" in err
    assert alertmanager.requests == []


def test_add_refuses_a_url_that_is_not_http(tmp_path: Path) -> None:
    secret = tmp_path / "secret"
    secret.mkdir()
    rc, err, payload = _run(tmp_path, "list", "--url", f"file://{secret}")
    assert rc == 2
    assert "http" in err
    assert payload["status"] == "failure"


def test_unreachable_alertmanager_exits_2_with_a_report(tmp_path: Path) -> None:
    rc, err, payload = _run(tmp_path, *_add(_closed_port_url(), "--apply"))
    assert rc == 2
    assert "Traceback" not in err
    assert payload["status"] == "failure"
    assert payload["errors"]


def test_add_http_error_exits_2(tmp_path: Path, alertmanager: FakeAlertmanager) -> None:
    alertmanager.responses["POST"] = (500, b"boom")
    rc, _, payload = _run(tmp_path, *_add(alertmanager.url, "--apply"))
    assert rc == 2
    assert payload["status"] == "failure"
    assert any("HTTP 500" in e for e in payload["errors"])


def test_add_with_an_unreadable_answer_exits_2(
    tmp_path: Path, alertmanager: FakeAlertmanager
) -> None:
    """A 200 whose body carries no silenceID: the silence id was not obtained."""
    alertmanager.responses["POST"] = (200, b"not json")
    rc, err, payload = _run(tmp_path, *_add(alertmanager.url, "--apply"))
    assert rc == 2
    assert "silenceID" in err
    assert payload["status"] == "failure"


def test_list_counts_silences(tmp_path: Path, alertmanager: FakeAlertmanager) -> None:
    silences = [
        {"id": "a", "status": {"state": "active"}, "endsAt": "x", "comment": "c"},
        {"id": "b", "status": {"state": "expired"}, "endsAt": "y", "comment": "d"},
    ]
    alertmanager.responses["GET"] = (200, json.dumps(silences).encode())
    rc, err, payload = _run(tmp_path, "list", "--url", alertmanager.url)
    assert rc == 0, err
    assert payload["counts"] == {"total": 2, "active": 1}
    assert alertmanager.requests[0].path == "/api/v2/silences"


@pytest.mark.parametrize(
    "answer",
    [
        (500, b"boom"),
        (200, b"not json"),
        (200, b'{"not": "a list"}'),
        (200, b'[{"id": "a"}, "not an object"]'),
    ],
    ids=["http-500", "not-json", "not-a-list", "item-not-an-object"],
)
def test_list_exits_2_on_an_answer_it_cannot_use(
    tmp_path: Path, alertmanager: FakeAlertmanager, answer: tuple[int, bytes]
) -> None:
    alertmanager.responses["GET"] = answer
    rc, _, payload = _run(tmp_path, "list", "--url", alertmanager.url)
    assert rc == 2
    assert payload["status"] == "failure"


def test_expire_quotes_the_whole_id(tmp_path: Path, alertmanager: FakeAlertmanager) -> None:
    alertmanager.responses["DELETE"] = (200, b"")
    rc, err, payload = _run(
        tmp_path, "expire", "--url", alertmanager.url, "--id", "../silences", "--apply"
    )
    assert rc == 0, err
    assert payload["counts"]["expired"] == 1
    assert alertmanager.requests[0].path == "/api/v2/silence/..%2Fsilences"


def test_expire_not_found_exits_2(tmp_path: Path, alertmanager: FakeAlertmanager) -> None:
    alertmanager.responses["DELETE"] = (404, b"silence not found")
    rc, _, payload = _run(
        tmp_path, "expire", "--url", alertmanager.url, "--id", "missing", "--apply"
    )
    assert rc == 2
    assert any("HTTP 404" in e for e in payload["errors"])


def test_expire_requires_an_id(tmp_path: Path, alertmanager: FakeAlertmanager) -> None:
    rc, _, _ = _run(tmp_path, "expire", "--url", alertmanager.url, "--apply")
    assert rc == 2
    assert alertmanager.requests == []


def test_url_comes_from_the_environment(alertmanager: FakeAlertmanager, tmp_path: Path) -> None:
    alertmanager.responses["GET"] = (200, b"[]")
    result = run_script(
        SCRIPT_PATH,
        "list",
        env={"ALERTMANAGER_URL": alertmanager.url, "PATH": "/usr/bin:/bin", "HOME": str(tmp_path)},
    )
    assert result.returncode == 0, result.stderr
    assert len(alertmanager.requests) == 1


def test_help_exits_zero() -> None:
    result = run_script(SCRIPT_PATH, "--help")
    assert result.returncode == 0
    assert "silence" in result.stdout.lower()


# docs/style.md, "Universal CLI flags": every script answers --version with
# `utilifex <version>`, and the universal flags stand anywhere before `--`: before the
# subcommand and among its own options alike, as getopt(3) reads them.
@pytest.mark.parametrize(
    "args",
    [["--version"], ["add", "--version"], ["list", "--version"], ["expire", "--version"]],
    ids=["before-the-subcommand", "add", "list", "expire"],
)
def test_version_is_answered_at_every_level(args: list[str]) -> None:
    result = run_script(SCRIPT_PATH, *args)
    assert result.returncode == 0, result.stderr
    assert result.stdout.strip() == f"alertmanager-silence {__version__}"


def _subcommands(url: str) -> dict[str, list[str]]:
    """One call of each subcommand that, without a dry run, sends a request."""
    return {
        "add": [*_add(url), "--apply"],
        "list": ["list", "--url", url],
        "expire": ["expire", "--url", url, "--id", "abc", "--apply"],
    }


@pytest.mark.parametrize("subcommand", ["add", "list", "expire"])
def test_dry_run_after_the_subcommand_sends_nothing(
    tmp_path: Path, alertmanager: FakeAlertmanager, subcommand: str
) -> None:
    rc, err, payload = _run(tmp_path, *_subcommands(alertmanager.url)[subcommand], "--dry-run")
    assert rc == 0, err
    assert payload["status"] == "dry-run"
    assert "DRY-RUN" in err
    assert alertmanager.requests == []


@pytest.mark.parametrize("subcommand", ["add", "list", "expire"])
def test_universal_flags_before_the_subcommand_are_honoured(
    tmp_path: Path, alertmanager: FakeAlertmanager, subcommand: str
) -> None:
    report = tmp_path / "before.json"
    result = run_script(
        SCRIPT_PATH,
        "--dry-run",
        "--json-report",
        str(report),
        *_subcommands(alertmanager.url)[subcommand],
    )
    assert result.returncode == 0, result.stderr
    payload = json.loads(report.read_text(encoding="utf-8"))
    assert payload["status"] == "dry-run"
    assert payload["params"]["subcommand"] == subcommand
    assert alertmanager.requests == []


def test_a_universal_flag_after_dashes_is_not_taken(alertmanager: FakeAlertmanager) -> None:
    result = run_script(SCRIPT_PATH, "list", "--url", alertmanager.url, "--", "--dry-run")
    assert result.returncode == 2, result.stderr
    assert alertmanager.requests == []


def test_the_header_examples_paste_into_a_shell(tmp_path: Path) -> None:
    """bash, given the Examples as the module docstring renders them, runs three commands.

    A stand-in of the script's name, first on PATH, records the words bash passes it; each
    recorded command line then runs against the real script with --dry-run.
    """
    argvs = example_argvs(SCRIPT_PATH, tmp_path)
    assert argvs[1] == [
        "add",
        "--url",
        "http://am:9093",
        "--matcher",
        "alertname=DiskNearFull",
        "--matcher",
        "region=eu-west-1",
        "--duration",
        "2h",
        "--author",
        "ops",
        "--comment",
        "planned disk growth",
        "--apply",
    ]
    assert [argv[0] for argv in argvs] == ["list", "add", "expire"]
    for argv in argvs:
        result = run_script(SCRIPT_PATH, *argv, "--dry-run")
        assert result.returncode == 0, result.stderr


def test_a_bad_log_level_before_the_subcommand_exits_2(alertmanager: FakeAlertmanager) -> None:
    result = run_script(SCRIPT_PATH, "--log-level", "LOUD", "list", "--url", alertmanager.url)
    assert result.returncode == 2
    assert "--log-level" in result.stderr
    assert "'LOUD'" in result.stderr
    assert alertmanager.requests == []


# urllib's HTTPRedirectHandler.redirect_request copies every header but Content-Length and
# Content-Type to the redirected request, Authorization included, so a redirect hands the Basic
# credentials to whatever origin it names. A maintained client strips them: requests,
# SessionRedirectMixin.should_strip_auth, to another host, or another scheme or port except
# http to https on the default ports.
def test_basic_credentials_never_follow_a_redirect_to_another_origin(
    tmp_path: Path, alertmanager: FakeAlertmanager, elsewhere: FakeAlertmanager
) -> None:
    alertmanager.redirects[SILENCES] = elsewhere.url + SILENCES
    elsewhere.responses["GET"] = (200, b"[]")
    rc, err, _ = _run(tmp_path, "list", "--url", alertmanager.url, "--user", "ops:secret")
    assert rc == 0, err
    assert alertmanager.requests[0].authorization is not None
    [followed] = elsewhere.requests
    assert followed.authorization is None


def test_basic_credentials_follow_a_redirect_within_the_same_origin(
    tmp_path: Path, alertmanager: FakeAlertmanager
) -> None:
    # Control: the same origin keeps them, as the redirect would be useless without them.
    alertmanager.redirects["/old" + SILENCES] = alertmanager.url + SILENCES
    alertmanager.responses["GET"] = (200, b"[]")
    rc, err, _ = _run(tmp_path, "list", "--url", alertmanager.url + "/old", "--user", "ops:secret")
    assert rc == 0, err
    basic = "Basic " + base64.b64encode(b"ops:secret").decode()
    assert [(r.path, r.authorization) for r in alertmanager.requests] == [
        ("/old/api/v2/silences", basic),
        ("/api/v2/silences", basic),
    ]


def test_a_post_that_is_redirected_is_not_followed_as_a_get_and_exits_2(
    tmp_path: Path, alertmanager: FakeAlertmanager, elsewhere: FakeAlertmanager
) -> None:
    # urllib turns a POST answered 301, 302 or 303 into a GET without its body: the silence
    # would not be created, and a 200 from the new location would read as if it had been.
    alertmanager.redirects[SILENCES] = elsewhere.url + SILENCES
    elsewhere.responses["GET"] = (200, b'{"silenceID": "not-created"}')
    rc, _, payload = _run(tmp_path, *_add(alertmanager.url, "--apply"))
    assert rc == 2
    # The POST reached the path answered with the redirect, so the refusal is the redirect's.
    assert [(r.method, r.path) for r in alertmanager.requests] == [("POST", SILENCES)]
    assert payload["status"] == "failure"
    assert elsewhere.requests == []
