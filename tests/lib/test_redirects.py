"""Tests for `utilifex.redirects`."""

from __future__ import annotations

import threading
import urllib.error
import urllib.request
from collections.abc import Iterator
from dataclasses import dataclass, field
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest

from utilifex import redirects
from utilifex.redirects import credential_safe_opener

BASIC = "Basic b3BzOnNlY3JldA=="


@pytest.mark.parametrize(
    ("old", "new", "strip"),
    [
        # One case for each branch of the rule, and its default-port and upgrade exceptions.
        ("http://example.com/foo", "http://another.example.com/", True),
        ("http://example.com/foo", "https://example.com/bar", False),
        ("http://example.com:80/foo", "https://example.com/bar", False),
        ("http://example.com/foo", "https://example.com:443/bar", False),
        ("https://example.com:443/foo", "http://example.com/bar", True),
        ("https://example.com:443/foo", "https://example.com:8443/bar", True),
        ("http://example.com:80/foo", "http://example.com:8080/bar", True),
        ("http://example.com:8080/foo", "https://example.com/bar", True),
        ("https://example.com/foo", "https://example.com:443/bar", False),
        ("http://example.com/foo", "http://example.com:80/bar", False),
        ("http://example.com/foo", "http://example.com/bar", False),
    ],
)
def test_credentials_are_stripped_exactly_when_the_origin_changes(
    old: str, new: str, *, strip: bool
) -> None:
    # The rule under test, private: the scripts use only credential_safe_opener.
    should_strip_auth = redirects._should_strip_auth  # noqa: SLF001  # pyright: ignore[reportPrivateUsage]
    assert should_strip_auth(old, new) is strip


def _empty_seen() -> list[tuple[str, str, str | None]]:
    return []


@dataclass
class _Server:
    """A local server: answers 302 to `location` for paths under /moved, else 200 "ok"."""

    url: str = ""
    location: str = ""
    seen: list[tuple[str, str, str | None]] = field(default_factory=_empty_seen)


def _serve() -> Iterator[_Server]:
    server_state = _Server()

    class Handler(BaseHTTPRequestHandler):
        def _answer(self) -> None:
            length = int(self.headers.get("Content-Length") or 0)
            if length:
                self.rfile.read(length)
            server_state.seen.append((self.command, self.path, self.headers.get("Authorization")))
            if self.path.startswith("/moved"):
                self.send_response(302)
                self.send_header("Location", server_state.location)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            self.send_response(200)
            self.send_header("Content-Length", "2")
            self.end_headers()
            self.wfile.write(b"ok")

        do_GET = _answer  # noqa: N815 - the names http.server dispatches to
        do_POST = _answer  # noqa: N815
        do_DELETE = _answer  # noqa: N815

        def log_message(self, format: str, *args: object) -> None:  # noqa: A002 - base signature
            del format, args

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server_state.url = f"http://127.0.0.1:{server.server_address[1]}"
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        yield server_state
    finally:
        server.shutdown()
        server.server_close()


@pytest.fixture
def origin() -> Iterator[_Server]:
    """The server the request is sent to."""
    yield from _serve()


@pytest.fixture
def other() -> Iterator[_Server]:
    """A server on another port: another origin."""
    yield from _serve()


def _open(url: str, method: str = "GET") -> bytes:
    body = b"{}" if method == "POST" else None
    request = urllib.request.Request(  # noqa: S310 - a local http URL
        url, method=method, headers={"Authorization": BASIC}, data=body
    )
    with credential_safe_opener().open(request, timeout=10) as response:
        return response.read()


def test_a_redirect_to_another_origin_is_followed_without_the_credentials(
    origin: _Server, other: _Server
) -> None:
    origin.location = f"{other.url}/target"
    assert _open(f"{origin.url}/moved") == b"ok"
    assert other.seen == [("GET", "/target", None)]


def test_a_redirect_within_the_origin_keeps_the_credentials(origin: _Server) -> None:
    origin.location = f"{origin.url}/target"
    assert _open(f"{origin.url}/moved") == b"ok"
    assert origin.seen == [("GET", "/moved", BASIC), ("GET", "/target", BASIC)]


@pytest.mark.parametrize("method", ["POST", "DELETE"])
def test_a_redirect_of_a_request_that_is_not_a_get_is_not_followed(
    origin: _Server, method: str
) -> None:
    # urllib turns a POST answered 302 into a GET without its body: not the request made.
    origin.location = f"{origin.url}/target"
    with pytest.raises(urllib.error.HTTPError) as caught:
        _open(f"{origin.url}/moved", method)
    caught.value.close()
    assert caught.value.code == 302  # noqa: PLR2004 - the redirect's own status
    assert [path for _, path, _ in origin.seen] == ["/moved"]


def test_a_redirect_to_a_scheme_other_than_http_is_not_followed(origin: _Server) -> None:
    origin.location = "file:///etc/passwd"
    with pytest.raises(urllib.error.HTTPError) as caught:
        _open(f"{origin.url}/moved")
    caught.value.close()
    assert caught.value.code == 302  # noqa: PLR2004 - the redirect's own status
