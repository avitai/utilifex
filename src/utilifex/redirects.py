"""Follow an HTTP redirect without carrying credentials to another origin.

urllib's own `HTTPRedirectHandler.redirect_request` copies every header of the request but
Content-Length and Content-Type to the redirected one, Authorization included, so a redirect
hands the credentials to whatever host it names. `credential_safe_opener` follows redirects as
requests does instead (`SessionRedirectMixin.should_strip_auth`, src/requests/sessions.py):
within the same origin the credentials go along; to another hostname, or another scheme or port
except http to https on the default ports, they are dropped. `docker/registry-cleanup.py` and
`monitoring/alertmanager-silence.py` send Basic or bearer credentials through it.

A redirect is followed only for GET and HEAD, to an http or https URL. urllib turns a POST
answered 301, 302 or 303 into a GET without its body; that is not the request the caller made,
and its answer would be read as the answer to it, so it is refused, as a DELETE's is (urllib
follows 307 and 308 for GET and HEAD alone). A refused redirect raises the
`urllib.error.HTTPError` urllib raises for one it does not follow, so the caller sees its status.
"""

from __future__ import annotations

import urllib.error
import urllib.parse
import urllib.request
from http.client import HTTPMessage
from typing import IO, Final

_DEFAULT_PORTS: Final = {"http": 80, "https": 443}
_FOLLOWED_METHODS: Final = frozenset({"GET", "HEAD"})


def _should_strip_auth(old_url: str, new_url: str) -> bool:
    """Whether a redirect from `old_url` to `new_url` leaves the origin the credentials are for.

    The rule of requests' `SessionRedirectMixin.should_strip_auth`: another hostname strips
    them; so does another scheme or port, except http to https on the default ports and a port
    written out where the scheme's default is meant.
    """
    old = urllib.parse.urlsplit(old_url)
    new = urllib.parse.urlsplit(new_url)
    if old.hostname != new.hostname:
        return True
    upgraded = old.scheme == "http" and new.scheme == "https"
    if upgraded and old.port in (80, None) and new.port in (443, None):
        return False
    default = (_DEFAULT_PORTS.get(old.scheme), None)
    if old.scheme == new.scheme and old.port in default and new.port in default:
        return False
    return old.port != new.port or old.scheme != new.scheme


class _CredentialSafeRedirects(urllib.request.HTTPRedirectHandler):
    """urllib's redirect handling, without carrying credentials to another origin."""

    def redirect_request(
        self,
        req: urllib.request.Request,
        fp: IO[bytes],
        code: int,
        msg: str,
        headers: HTTPMessage,
        newurl: str,
    ) -> urllib.request.Request | None:
        if (
            urllib.parse.urlsplit(newurl).scheme not in _DEFAULT_PORTS
            or req.get_method() not in _FOLLOWED_METHODS
        ):
            raise urllib.error.HTTPError(req.full_url, code, msg, headers, fp)
        new = super().redirect_request(req, fp, code, msg, headers, newurl)
        if new is not None and _should_strip_auth(req.full_url, newurl):
            new.remove_header("Authorization")
        return new


def credential_safe_opener() -> urllib.request.OpenerDirector:
    """An opener whose redirects keep credentials within their origin and keep the method.

    Returns:
        A `urllib.request.OpenerDirector`, used as `urlopen` is: `opener.open(request,
        timeout=...)`. A redirect it does not follow raises `urllib.error.HTTPError` with the
        redirect's own status.
    """
    return urllib.request.build_opener(_CredentialSafeRedirects)
