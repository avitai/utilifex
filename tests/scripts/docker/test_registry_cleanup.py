"""Tests for `scripts/docker/registry-cleanup.py`, run against a fake registry on localhost.

Every test drives the script from its command line, the way a user does, against a small HTTP
server that answers the parts of the OCI distribution API the script uses, and records each
DELETE it receives. The behaviour the fake gives the registry is quoted from the specifications:

- OCI distribution specification (opencontainers/distribution-spec, spec.md), "Listing Tags":
  "A `Link` header MAY be included in the response when additional tags are available." and
  "If included, the `Link` header MUST be set according to [RFC 5988] ... with the Relation Type
  `rel="next"`." The Docker Registry HTTP API V2 (distribution/distribution, docs/content/spec/
  api.md, "Listing Image Tags > Pagination"): "The above process should then be repeated until
  the `Link` header is no longer set in the response."
- OCI spec, "Pulling manifests": "The client SHOULD include an `Accept` header indicating which
  manifest content types it supports." and, of `Docker-Content-Digest`: "Most clients MAY ignore
  the value, but if it is used, the client MUST verify the value matches the returned manifest."
- Docker Registry HTTP API V2, "Deleting an Image": "For deletes, `reference` *must* be a digest
  or the delete will fail.", and the note that the manifest must be fetched with the `Accept`
  header naming its type "to obtain the correct digest to delete". A registry that is not told a
  client accepts a manifest list answers with one platform's image manifest instead, as
  distribution does for an old client; the fake does the same, so a client that leaves the index
  types out of `Accept` reads the wrong digest.
- OCI spec, "Deleting Manifests": "Upon success, the registry MUST respond with a `202 Accepted`
  code." and "If manifest deletion is disabled, the registry MUST respond with either a
  `400 Bad Request` or a `405 Method Not Allowed`."

Dates are fixed far in the past (2000) and far in the future (2999), so no test reads a clock.
"""

from __future__ import annotations

import hashlib
import json
import threading
import urllib.parse
from collections.abc import Iterable, Iterator
from dataclasses import dataclass, field
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import cast

import pytest

from script_runner import run_script

REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPT_PATH = REPO_ROOT / "scripts" / "docker" / "registry-cleanup.py"

OCI_MANIFEST = "application/vnd.oci.image.manifest.v1+json"
OCI_INDEX = "application/vnd.oci.image.index.v1+json"
DOCKER_MANIFEST = "application/vnd.docker.distribution.manifest.v2+json"
DOCKER_LIST = "application/vnd.docker.distribution.manifest.list.v2+json"
OLD = "2000-01-01T00:00:00Z"
NEW = "2999-01-01T00:00:00Z"


def _digest(body: bytes) -> str:
    return "sha256:" + hashlib.sha256(body).hexdigest()


def _empty_strs() -> list[str]:
    return []


def _empty_blobs() -> dict[str, tuple[str, bytes]]:
    return {}


@dataclass
class FakeRegistry:
    """State the fake serves: repositories, tag -> digest, digest -> (media type, body)."""

    tags: dict[str, dict[str, str]] = field(default_factory=dict[str, dict[str, str]])
    manifests: dict[str, tuple[str, bytes]] = field(default_factory=_empty_blobs)
    blobs: dict[str, bytes] = field(default_factory=dict[str, bytes])
    tag_page_size: int = 1000
    failing_tags: set[str] = field(default_factory=set[str])
    omit_digest_header: bool = False
    wrong_digest_header: bool = False
    delete_status: HTTPStatus = HTTPStatus.ACCEPTED
    deletes: list[str] = field(default_factory=_empty_strs)
    next_link_host: str | None = None
    vanished: list[str] = field(default_factory=_empty_strs)
    tag_list_status: HTTPStatus = HTTPStatus.OK
    # Answer a blob GET, or a DELETE, with 307 to this URL prefix, as registries do to send
    # blob and manifest requests to a storage host. The Location names the blob or manifest by
    # the digest this server holds, never by text the request sent.
    redirect_blobs_to: str | None = None
    redirect_delete_to: str | None = None
    # Each request's (method, path, Authorization header or None), at this server.
    seen: list[tuple[str, str, str | None]] = field(
        default_factory=list[tuple[str, str, str | None]]
    )

    def image(self, created: str | None, platform: str = "amd64") -> str:
        """Store an image manifest whose config says `created`; return the manifest digest."""
        config: dict[str, object] = {"architecture": platform, "os": "linux"}
        if created is not None:
            config["created"] = created
        config_body = json.dumps(config).encode()
        self.blobs[_digest(config_body)] = config_body
        manifest = json.dumps(
            {
                "schemaVersion": 2,
                "mediaType": DOCKER_MANIFEST,
                "config": {"digest": _digest(config_body), "size": len(config_body)},
                "layers": [],
            }
        ).encode()
        self.manifests[_digest(manifest)] = (DOCKER_MANIFEST, manifest)
        return _digest(manifest)

    def index(self, children: list[str], media_type: str = DOCKER_LIST) -> str:
        """Store an index (manifest list) over `children`; return its digest."""
        body = json.dumps(
            {
                "schemaVersion": 2,
                "mediaType": media_type,
                "manifests": [
                    {
                        "mediaType": DOCKER_MANIFEST,
                        "digest": child,
                        "size": len(self.manifests[child][1]),
                        "platform": {"architecture": "amd64", "os": "linux"},
                    }
                    for child in children
                ],
            }
        ).encode()
        self.manifests[_digest(body)] = (media_type, body)
        return _digest(body)


def _held(names: Iterable[str], requested: str) -> str | None:
    """The one of `names` equal to `requested`, or None.

    A header the fake sends names what the fake holds, never text the request sent, so no
    request can put a line break into a response header.
    """
    return next((name for name in names if name == requested), None)


class _Handler(BaseHTTPRequestHandler):
    registry: FakeRegistry

    def log_message(self, format: str, *args: object) -> None:  # noqa: A002 - base signature
        del format, args

    def _send(self, status: int, body: bytes, headers: dict[str, str] | None = None) -> None:
        self.send_response(status)
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _tags(self, requested: str, query: dict[str, list[str]]) -> None:
        # The repository's name as this server holds it: the Link header below carries it.
        repo = _held(self.registry.tags, requested)
        if repo is None:
            self._send(HTTPStatus.NOT_FOUND, b'{"errors":[{"code":"NAME_UNKNOWN"}]}')
            return
        if self.registry.tag_list_status != HTTPStatus.OK:
            self._send(self.registry.tag_list_status, b'{"errors":[{"code":"UNAUTHORIZED"}]}')
            return
        names = sorted(self.registry.tags[repo])
        last = query.get("last", [""])[0]
        start = names.index(last) + 1 if last else 0
        page = names[start : start + self.registry.tag_page_size]
        headers: dict[str, str] = {"Content-Type": "application/json"}
        if start + self.registry.tag_page_size < len(names):
            host = self.registry.next_link_host or ""
            quoted = urllib.parse.quote(repo)
            headers["Link"] = f'<{host}/v2/{quoted}/tags/list?n=1000&last={page[-1]}>; rel="next"'
        self._send(HTTPStatus.OK, json.dumps({"name": repo, "tags": page}).encode(), headers)

    def _manifest(self, repo: str, reference: str) -> None:
        digest = reference
        if not reference.startswith("sha256:"):
            if reference in self.registry.failing_tags:
                self._send(HTTPStatus.INTERNAL_SERVER_ERROR, b"boom")
                return
            digest = self.registry.tags[repo][reference]
        media_type, body = self.registry.manifests[digest]
        accept = self.headers.get("Accept", "")
        if media_type == DOCKER_LIST and DOCKER_LIST not in accept:
            # distribution's answer to a client that does not accept a manifest list: the
            # default platform's image manifest, under that manifest's own digest.
            digest = json.loads(body)["manifests"][0]["digest"]
            media_type, body = self.registry.manifests[digest]
        headers = {"Content-Type": media_type}
        if self.registry.wrong_digest_header:
            headers["Docker-Content-Digest"] = _digest(b"something else")
        elif not self.registry.omit_digest_header:
            headers["Docker-Content-Digest"] = digest
        self._send(HTTPStatus.OK, body, headers)

    def _redirect(self, prefix: str, held: Iterable[str], requested: str) -> None:
        """Answer 307 to the digest of `held` the request names, under `prefix`; else 404."""
        digest = _held(held, urllib.parse.unquote(requested))
        if digest is None:
            self._send(HTTPStatus.NOT_FOUND, b"")
            return
        self._send(HTTPStatus.TEMPORARY_REDIRECT, b"", {"Location": f"{prefix}/storage/{digest}"})

    def _record(self) -> None:
        self.registry.seen.append((self.command, self.path, self.headers.get("Authorization")))

    def do_GET(self) -> None:  # noqa: N802 - BaseHTTPRequestHandler's name
        self._record()
        url = urllib.parse.urlsplit(self.path)
        query = urllib.parse.parse_qs(url.query)
        parts = url.path.split("/")
        if url.path == "/v2/_catalog":
            names = sorted([*self.registry.tags, *self.registry.vanished])
            body = json.dumps({"repositories": names}).encode()
            self._send(HTTPStatus.OK, body, {"Content-Type": "application/json"})
        elif url.path.endswith("/tags/list"):
            self._tags(urllib.parse.unquote("/".join(parts[2:-2])), query)
        elif "manifests" in parts:
            at = parts.index("manifests")
            repo = urllib.parse.unquote("/".join(parts[2:at]))
            self._manifest(repo, urllib.parse.unquote(parts[at + 1]))
        elif "blobs" in parts and self.registry.redirect_blobs_to:
            self._redirect(self.registry.redirect_blobs_to, self.registry.blobs, parts[-1])
        elif "blobs" in parts or parts[1] == "storage":
            self._send(HTTPStatus.OK, self.registry.blobs[urllib.parse.unquote(parts[-1])])
        else:
            self._send(HTTPStatus.NOT_FOUND, b"")

    def do_DELETE(self) -> None:  # noqa: N802 - BaseHTTPRequestHandler's name
        self._record()
        if self.registry.redirect_delete_to:
            reference = urllib.parse.urlsplit(self.path).path.split("/")[-1]
            self._redirect(self.registry.redirect_delete_to, self.registry.manifests, reference)
            return
        reference = urllib.parse.unquote(urllib.parse.urlsplit(self.path).path.split("/")[-1])
        if self.registry.delete_status == HTTPStatus.ACCEPTED:
            self.registry.deletes.append(reference)
        self._send(self.registry.delete_status, b"")


def _serve(state: FakeRegistry) -> Iterator[tuple[FakeRegistry, str]]:
    handler = type("Handler", (_Handler,), {"registry": state})
    server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        yield state, f"http://127.0.0.1:{server.server_address[1]}"
    finally:
        server.shutdown()
        server.server_close()


@pytest.fixture
def registry() -> Iterator[tuple[FakeRegistry, str]]:
    yield from _serve(FakeRegistry())


@pytest.fixture
def storage(registry: tuple[FakeRegistry, str]) -> Iterator[tuple[FakeRegistry, str]]:
    """A second server, another origin (another port), serving the registry's blobs."""
    yield from _serve(FakeRegistry(blobs=registry[0].blobs, manifests=registry[0].manifests))


def _run(url: str, tmp_path: Path, *args: str) -> tuple[int, dict[str, object], str]:
    report = tmp_path / "report.json"
    result = run_script(
        SCRIPT_PATH,
        "--registry",
        url,
        "--keep-last",
        "0",
        "--age",
        "30",
        *args,
        "--json-report",
        str(report),
        timeout=60,
    )
    payload: dict[str, object] = json.loads(report.read_text(encoding="utf-8"))
    return result.returncode, payload, result.stderr


def _messages(payload: dict[str, object], key: str) -> list[str]:
    value = payload[key]
    assert isinstance(value, list)
    return [str(m) for m in cast("list[object]", value)]


def _counts(payload: dict[str, object]) -> dict[str, object]:
    counts = payload["counts"]
    assert isinstance(counts, dict)
    return cast("dict[str, object]", counts)


def test_an_old_tag_is_deleted_by_its_digest(
    registry: tuple[FakeRegistry, str], tmp_path: Path
) -> None:
    state, url = registry
    old = state.image(OLD)
    state.tags["myorg/api"] = {"build-1": old, "build-2": state.image(NEW)}
    rc, payload, _ = _run(url, tmp_path, "--apply")
    assert rc == 0
    assert state.deletes == [old]
    assert payload["status"] == "success"
    assert _counts(payload)["tags_deleted"] == 1


def test_a_kept_tag_whose_manifest_cannot_be_read_stops_deletes_in_its_repository(
    registry: tuple[FakeRegistry, str], tmp_path: Path
) -> None:
    """`latest` matches --keep but its GET fails: its digest is unknown, so nothing may go."""
    state, url = registry
    shared = state.image(OLD)
    state.tags["myorg/api"] = {"latest": shared, "build-1": shared}
    state.failing_tags.add("latest")
    rc, payload, _ = _run(url, tmp_path, "--keep", "^latest$", "--apply")
    assert state.deletes == []
    assert rc == 2
    assert payload["status"] == "failure"
    assert any("latest" in m for m in _messages(payload, "errors"))


def test_a_failing_manifest_in_one_repository_leaves_the_others_processed(
    registry: tuple[FakeRegistry, str], tmp_path: Path
) -> None:
    state, url = registry
    old_a = state.image(OLD, platform="a")
    old_b = state.image(OLD, platform="b")
    state.tags["broken"] = {"x": old_a}
    state.tags["fine"] = {"y": old_b}
    state.failing_tags.add("x")
    rc, _, _ = _run(url, tmp_path, "--apply")
    assert state.deletes == [old_b]
    assert rc == 2


def test_every_manifest_get_failing_exits_2(
    registry: tuple[FakeRegistry, str], tmp_path: Path
) -> None:
    state, url = registry
    state.tags["myorg/api"] = {"a": state.image(OLD), "b": state.image(NEW)}
    state.failing_tags.update({"a", "b"})
    rc, payload, _ = _run(url, tmp_path)
    assert rc == 2
    assert payload["status"] == "failure"


def test_a_kept_tag_on_a_later_page_protects_its_digest(
    registry: tuple[FakeRegistry, str], tmp_path: Path
) -> None:
    """Tags arrive one per page: `latest` is on page 2, behind a Link header."""
    state, url = registry
    shared = state.image(OLD)
    state.tags["myorg/api"] = {"build-1": shared, "latest": shared}
    state.tag_page_size = 1
    rc, payload, _ = _run(url, tmp_path, "--keep", "^latest$", "--apply")
    assert state.deletes == []
    assert rc == 0
    assert _counts(payload)["tags_kept"] == 2


def test_an_old_tag_on_a_later_page_is_considered(
    registry: tuple[FakeRegistry, str], tmp_path: Path
) -> None:
    state, url = registry
    old = state.image(OLD)
    state.tags["myorg/api"] = {"a-new": state.image(NEW), "z-old": old}
    state.tag_page_size = 1
    rc, _, _ = _run(url, tmp_path, "--apply")
    assert rc == 0
    assert state.deletes == [old]


def test_a_next_link_to_another_host_is_refused(
    registry: tuple[FakeRegistry, str], tmp_path: Path
) -> None:
    """Following it would send the registry credentials to another host."""
    state, url = registry
    state.tags["myorg/api"] = {"a": state.image(OLD), "b": state.image(OLD, platform="arm")}
    state.tag_page_size = 1
    state.next_link_host = "http://elsewhere.invalid"
    rc, payload, _ = _run(url, tmp_path, "--apply")
    assert state.deletes == []
    assert rc == 2
    assert any("elsewhere.invalid" in m for m in _messages(payload, "errors"))


def test_an_old_index_is_deleted_by_the_index_digest_not_a_platform_digest(
    registry: tuple[FakeRegistry, str], tmp_path: Path
) -> None:
    """Without the index types in Accept the registry answers with a child manifest."""
    state, url = registry
    child = state.image(OLD)
    index = state.index([child])
    state.tags["myorg/api"] = {"build-1": index}
    rc, _, _ = _run(url, tmp_path, "--apply")
    assert rc == 0
    assert state.deletes == [index]


def test_an_image_inside_a_kept_index_is_not_deleted(
    registry: tuple[FakeRegistry, str], tmp_path: Path
) -> None:
    """`latest` is an index over `child`; old `build-1` names `child` directly."""
    state, url = registry
    child = state.image(OLD)
    state.tags["myorg/api"] = {"latest": state.index([child], OCI_INDEX), "build-1": child}
    rc, _, _ = _run(url, tmp_path, "--keep", "^latest$", "--apply")
    assert rc == 0
    assert state.deletes == []


def test_a_missing_digest_header_is_computed_from_the_body(
    registry: tuple[FakeRegistry, str], tmp_path: Path
) -> None:
    state, url = registry
    old = state.image(OLD)
    state.tags["myorg/api"] = {"build-1": old}
    state.omit_digest_header = True
    rc, _, _ = _run(url, tmp_path, "--apply")
    assert rc == 0
    assert state.deletes == [old]


def test_a_digest_header_that_does_not_match_the_body_stops_deletes(
    registry: tuple[FakeRegistry, str], tmp_path: Path
) -> None:
    state, url = registry
    state.tags["myorg/api"] = {"build-1": state.image(OLD)}
    state.wrong_digest_header = True
    rc, _, _ = _run(url, tmp_path, "--apply")
    assert state.deletes == []
    assert rc == 2


def test_two_old_tags_on_one_digest_send_one_delete(
    registry: tuple[FakeRegistry, str], tmp_path: Path
) -> None:
    state, url = registry
    old = state.image(OLD)
    state.tags["myorg/api"] = {"a": old, "b": old}
    rc, payload, _ = _run(url, tmp_path, "--apply")
    assert rc == 0
    assert state.deletes == [old]
    assert _counts(payload)["tags_deleted"] == 2


def test_without_apply_nothing_is_deleted_and_the_report_says_dry_run(
    registry: tuple[FakeRegistry, str], tmp_path: Path
) -> None:
    state, url = registry
    state.tags["myorg/api"] = {"build-1": state.image(OLD), "build-2": state.image(NEW)}
    rc, payload, _ = _run(url, tmp_path)
    assert rc == 0
    assert state.deletes == []
    assert payload["status"] == "dry-run"
    counts = _counts(payload)
    assert counts["tags_deleted"] == 0
    assert counts["tags_would_delete"] == 1


def test_dry_run_flag_overrides_apply(registry: tuple[FakeRegistry, str], tmp_path: Path) -> None:
    state, url = registry
    state.tags["myorg/api"] = {"build-1": state.image(OLD)}
    rc, payload, _ = _run(url, tmp_path, "--apply", "--dry-run")
    assert rc == 0
    assert state.deletes == []
    assert payload["status"] == "dry-run"


def test_a_refused_delete_exits_2(registry: tuple[FakeRegistry, str], tmp_path: Path) -> None:
    state, url = registry
    state.tags["myorg/api"] = {"build-1": state.image(OLD)}
    state.delete_status = HTTPStatus.METHOD_NOT_ALLOWED
    rc, payload, _ = _run(url, tmp_path, "--apply")
    assert rc == 2
    assert payload["status"] == "failure"
    assert any("REGISTRY_STORAGE_DELETE_ENABLED" in m for m in _messages(payload, "errors"))


def test_keep_regex_retains_an_old_tag(registry: tuple[FakeRegistry, str], tmp_path: Path) -> None:
    state, url = registry
    old = state.image(OLD)
    release = state.image(OLD, platform="release")
    state.tags["myorg/api"] = {"v1.2.3": release, "build-100": old}
    rc, _, _ = _run(url, tmp_path, "--keep", r"^v\d+\.\d+\.\d+$", "--apply")
    assert rc == 0
    assert state.deletes == [old]


def test_keep_last_retains_the_newest_old_tags(
    registry: tuple[FakeRegistry, str], tmp_path: Path
) -> None:
    state, url = registry
    digests = {
        f"t{n}": state.image(f"20{10 + n:02d}-01-01T00:00:00Z", platform=str(n)) for n in range(4)
    }
    state.tags["myorg/api"] = dict(digests)
    report = tmp_path / "r.json"
    result = run_script(
        SCRIPT_PATH, "--registry", url, "--keep-last", "2", "--apply", "--json-report", str(report)
    )
    assert result.returncode == 0
    assert sorted(state.deletes) == sorted([digests["t0"], digests["t1"]])


def test_an_image_without_a_created_date_is_kept(
    registry: tuple[FakeRegistry, str], tmp_path: Path
) -> None:
    state, url = registry
    state.tags["myorg/api"] = {"undated": state.image(None)}
    rc, _, _ = _run(url, tmp_path, "--apply")
    assert rc == 0
    assert state.deletes == []


def test_a_vanished_repository_is_a_warning_not_a_deletion(
    registry: tuple[FakeRegistry, str], tmp_path: Path
) -> None:
    """The catalog lists it; the tag list answers 404 NAME_UNKNOWN: it was removed meanwhile."""
    state, url = registry
    state.vanished.append("gone")
    old = state.image(OLD)
    state.tags["kept-going"] = {"build-1": old}
    rc, payload, _ = _run(url, tmp_path, "--apply")
    assert rc == 0
    assert state.deletes == [old]
    assert _counts(payload)["repos_scanned"] == 2
    assert any("gone" in m for m in _messages(payload, "warnings"))


def test_a_tag_list_error_exits_2(registry: tuple[FakeRegistry, str], tmp_path: Path) -> None:
    """A status other than 200 or 404 on the tag list is a failure, not an empty repository."""
    state, url = registry
    state.tags["myorg/api"] = {"build-1": state.image(OLD)}
    state.tag_list_status = HTTPStatus.UNAUTHORIZED
    rc, payload, _ = _run(url, tmp_path, "--apply")
    assert rc == 2
    assert payload["status"] == "failure"
    assert state.deletes == []


@pytest.mark.parametrize("registry_url", ["", "file:///etc/passwd", "reg.local:5000"])
def test_a_registry_url_that_is_not_http_exits_2(registry_url: str, tmp_path: Path) -> None:
    report = tmp_path / "r.json"
    result = run_script(SCRIPT_PATH, "--registry", registry_url, "--json-report", str(report))
    assert result.returncode == 2
    assert json.loads(report.read_text(encoding="utf-8"))["status"] == "failure"


def test_user_without_a_colon_exits_2(tmp_path: Path) -> None:
    report = tmp_path / "r.json"
    result = run_script(
        SCRIPT_PATH,
        "--registry",
        "http://127.0.0.1:9",
        "--user",
        "alice",
        "--json-report",
        str(report),
    )
    assert result.returncode == 2
    assert "user:pass" in result.stderr


def test_an_unreachable_registry_exits_2(tmp_path: Path) -> None:
    report = tmp_path / "r.json"
    result = run_script(
        SCRIPT_PATH, "--registry", "http://127.0.0.1:9", "--json-report", str(report), timeout=60
    )
    assert result.returncode == 2
    assert json.loads(report.read_text(encoding="utf-8"))["status"] == "failure"


def test_an_invalid_keep_regex_exits_2(tmp_path: Path) -> None:
    result = run_script(SCRIPT_PATH, "--registry", "http://127.0.0.1:9", "--keep", "(")
    assert result.returncode == 2
    assert "--keep" in result.stderr


def test_help_exits_zero() -> None:
    result = run_script(SCRIPT_PATH, "--help")
    assert result.returncode == 0
    assert "--apply" in result.stdout


def test_an_age_reaching_before_the_calendar_is_a_usage_error() -> None:
    # 2^63 days makes timedelta raise OverflowError: it must be refused as a usage error.
    result = run_script(SCRIPT_PATH, "--registry", "http://127.0.0.1:9", "--age", str(2**63))

    assert result.returncode == 2
    assert "--age" in result.stderr
    assert "Traceback" not in result.stderr


# A maintained client strips credentials on a redirect to another origin: requests,
# src/requests/sessions.py, SessionRedirectMixin.rebuild_auth: "When being redirected we may want
# to strip authentication from the request to avoid leaking credentials", deleting Authorization
# when should_strip_auth(old, new) holds: another hostname, or another scheme or port (except
# http to https on the default ports). urllib's own redirect_request copies every header but
# Content-Length and Content-Type to the new request, Authorization included.


def test_basic_credentials_never_follow_a_redirect_to_another_origin(
    registry: tuple[FakeRegistry, str],
    storage: tuple[FakeRegistry, str],
    tmp_path: Path,
) -> None:
    state, url = registry
    store, store_url = storage
    state.tags["app"] = {"old": state.image(OLD)}
    state.redirect_blobs_to = store_url
    rc, _, _ = _run(url, tmp_path, "--user", "alice:secret")
    assert rc == 0
    assert [p for m, p, _ in store.seen if m == "GET" and "/storage/" in p]
    assert [auth for _, _, auth in store.seen] == [None] * len(store.seen)
    assert all(auth and auth.startswith("Basic ") for _, _, auth in state.seen)


def test_credentials_follow_a_redirect_within_the_same_origin(
    registry: tuple[FakeRegistry, str], tmp_path: Path
) -> None:
    state, url = registry
    state.tags["app"] = {"old": state.image(OLD)}
    state.redirect_blobs_to = url
    rc, _, _ = _run(url, tmp_path, "--user", "alice:secret")
    assert rc == 0
    storage_hits = [auth for _, p, auth in state.seen if p.startswith("/storage/")]
    assert storage_hits
    assert all(auth and auth.startswith("Basic ") for auth in storage_hits)


def test_a_delete_redirected_to_another_origin_is_not_followed_and_exits_2(
    registry: tuple[FakeRegistry, str],
    storage: tuple[FakeRegistry, str],
    tmp_path: Path,
) -> None:
    state, url = registry
    store, store_url = storage
    state.tags["app"] = {"old": state.image(OLD)}
    state.redirect_delete_to = store_url
    rc, payload, _ = _run(url, tmp_path, "--user", "alice:secret", "--apply")
    assert rc == 2
    assert [m for m, _, _ in store.seen if m == "DELETE"] == []
    assert store.deletes == []
    assert any("307" in e for e in _messages(payload, "errors"))


def test_a_redirect_to_a_scheme_other_than_http_is_not_followed(
    registry: tuple[FakeRegistry, str], tmp_path: Path
) -> None:
    state, url = registry
    state.tags["app"] = {"old": state.image(OLD)}
    state.redirect_blobs_to = "ftp://127.0.0.1:9"
    rc, payload, stderr = _run(url, tmp_path, "--user", "alice:secret", "--apply")
    assert rc == 2
    assert "Traceback" not in stderr
    assert state.deletes == []
    assert any("307" in e for e in _messages(payload, "errors"))
