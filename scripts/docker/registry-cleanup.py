#!/usr/bin/env python3
r"""Purpose: prune old tags from a Docker Registry v2 / OCI registry via the HTTP API.

Tags: docker, registry, cleanup, retention
Deps-Required:
Deps-Optional:
OS: both
Status: released

Walks the repositories a registry lists in `/v2/_catalog`, lists every tag (following the
`Link: rel="next"` pages), and deletes the manifest behind each tag whose image was created more
than `--age` days ago. Nothing is deleted without `--apply`: the default run, and any run with
`--dry-run`, reports what would go with status `dry-run`.

A delete removes a manifest by digest, so it removes every tag that points to it. A tag is
therefore deleted only when no kept tag points to the same manifest, and no kept tag's image
index (a multi-platform image) lists it. Kept tags are the ones matching `--keep`, the
`--keep-last N` newest per repository, the ones newer than `--age` days, and any whose creation
date the image does not record.

Manifests are requested with every manifest and index media type in `Accept`, so an image index
is read, and deleted, as the index rather than as one platform's image. The digest is the
`Docker-Content-Digest` header, checked against the body, or the body's sha256 when the header is
absent. A multi-platform image's date is its first real platform image's config date.

When any tag of a repository cannot be read, nothing in that repository is deleted: an unread tag
may be a kept one. The other repositories are processed and the run exits 2. A repository that
the catalog lists and the tag list answers with 404 has been removed meanwhile: a warning.

Exit status: 0 when everything was read (and, with `--apply`, every delete accepted); 2 when the
registry could not be read, a tag or manifest could not be read, a delete was refused, or an
argument is invalid. Schema 1 manifests are not handled: their digest is not the body's.

Authentication: `--user user:pass` or `REGISTRY_AUTH=user:pass` for Basic, or a bearer token you
already hold in `REGISTRY_TOKEN` (it wins over Basic). The script does not exchange credentials
for a token itself. A GET the registry redirects (to a storage host, say) is followed with the
credentials only within the same origin, as requests does (`should_strip_auth`): to another host,
or another scheme or port except http to https on the default ports, they are dropped. A redirect
to anything but http or https, and any redirect of a DELETE, is not followed: the DELETE is
reported as refused and the run exits 2.

Examples:
  registry-cleanup.py --registry https://registry.example.com --age 30
  registry-cleanup.py --registry https://reg.local:5000 --age 7 --apply
  registry-cleanup.py --registry https://reg.local:5000 \
      --keep '^v[0-9]+\.[0-9]+\.[0-9]+$' --keep-last 5 --apply

Caveats:
  - The registry must allow deletes (`REGISTRY_STORAGE_DELETE_ENABLED=true` on distribution);
    otherwise DELETE returns 405 or 400, which this script reports and exits 2 on.
  - Deleting a manifest does not free disk space; `registry garbage-collect` must run after.
    Recipe `registry-hygiene.md` walks through this.
"""

from __future__ import annotations

import hashlib
import os
import re
import urllib.error
import urllib.parse
import urllib.request
from base64 import b64encode
from collections.abc import Iterable
from dataclasses import dataclass, field
from datetime import UTC, datetime, timedelta
from http import HTTPStatus
from json import JSONDecodeError, loads
from pathlib import Path
from typing import Annotated, Final, cast

import typer

from utilifex.cli import (
    MAX_DAYS_AGO,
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
from utilifex.log import get_logger
from utilifex.redirects import credential_safe_opener
from utilifex.report import Report

logger = get_logger(__name__)

app = build_app(
    name="registry-cleanup",
    category="docker",
    help_text="Prune old tags from a Docker Registry v2 / OCI registry (dry-run unless --apply).",
)

DEFAULT_AGE_DAYS: Final = 30
DEFAULT_KEEP_LAST: Final = 5
HTTP_TIMEOUT_S: Final = 30
PAGE_SIZE: Final = 100

OCI_MANIFEST: Final = "application/vnd.oci.image.manifest.v1+json"
OCI_INDEX: Final = "application/vnd.oci.image.index.v1+json"
DOCKER_MANIFEST: Final = "application/vnd.docker.distribution.manifest.v2+json"
DOCKER_LIST: Final = "application/vnd.docker.distribution.manifest.list.v2+json"
INDEX_TYPES: Final = frozenset({OCI_INDEX, DOCKER_LIST})
IMAGE_TYPES: Final = frozenset({OCI_MANIFEST, DOCKER_MANIFEST})
MANIFEST_ACCEPT: Final = ", ".join([OCI_INDEX, DOCKER_LIST, OCI_MANIFEST, DOCKER_MANIFEST])
DIGEST_ALGORITHMS: Final = {"sha256": hashlib.sha256, "sha512": hashlib.sha512}
DELETE_DISABLED: Final = frozenset({HTTPStatus.BAD_REQUEST, HTTPStatus.METHOD_NOT_ALLOWED})
DELETE_ACCEPTED: Final = frozenset({HTTPStatus.ACCEPTED, HTTPStatus.NO_CONTENT})
LINK_RE: Final = re.compile(r"<([^>]*)>([^,<]*)")
REL_RE: Final = re.compile(r"""\brel\s*=\s*(?:"([^"]*)"|([^\s;,]+))""")


class RegistryError(Exception):
    """A registry request failed or returned something that cannot be used."""


@dataclass(frozen=True, slots=True)
class Response:
    """One HTTP response."""

    status: int
    headers: dict[str, str]
    body: bytes


@dataclass(frozen=True, slots=True)
class Manifest:
    """A manifest as fetched: its verified digest, media type and decoded body."""

    digest: str
    media_type: str
    payload: dict[str, object]


@dataclass(frozen=True, slots=True)
class TagInfo:
    """What a tag points to: the manifest digest, the image date and the digests it protects."""

    tag: str
    digest: str
    created: datetime | None
    protects: frozenset[str]


@dataclass(frozen=True, slots=True)
class Policy:
    """Which tags to keep."""

    cutoff: datetime
    keep_re: re.Pattern[str] | None
    keep_last: int


def _empty_strs() -> list[str]:
    return []


def _empty_digest_map() -> dict[str, list[str]]:
    return {}


@dataclass(slots=True)
class RepoResult:
    """One repository's outcome."""

    repo: str
    kept: list[str] = field(default_factory=_empty_strs)
    deleted: list[str] = field(default_factory=_empty_strs)
    would_delete: list[str] = field(default_factory=_empty_strs)
    errors: list[str] = field(default_factory=_empty_strs)
    warnings: list[str] = field(default_factory=_empty_strs)


def _as_object(value: object) -> dict[str, object]:
    """`value` when it is a JSON object, else an empty one."""
    return cast("dict[str, object]", value) if isinstance(value, dict) else {}


def _as_list(value: object) -> list[object]:
    """`value` when it is a JSON array, else an empty one."""
    return cast("list[object]", value) if isinstance(value, list) else []


def _json_object(body: bytes, what: str) -> dict[str, object]:
    """Decode a JSON object, or raise RegistryError naming `what`."""
    try:
        value: object = loads(body.decode("utf-8"))
    except (UnicodeDecodeError, JSONDecodeError) as e:
        raise RegistryError(f"{what}: not JSON: {e}") from e
    if not isinstance(value, dict):
        raise RegistryError(f"{what}: not a JSON object")
    return cast("dict[str, object]", value)


def _string_list(payload: dict[str, object], key: str, what: str) -> list[str]:
    """Read `payload[key]` as a list of strings; null or absent is an empty list."""
    value = payload.get(key)
    if value is not None and not isinstance(value, list):
        raise RegistryError(f"{what}: `{key}` is not a list")
    return [str(item) for item in _as_list(payload.get(key))]


def _next_link(link_header: str) -> str | None:
    """Return the target of the `rel="next"` link in a Link header (RFC 8288), if any."""
    for target, params in LINK_RE.findall(link_header):
        for quoted, bare in REL_RE.findall(params):
            if "next" in (quoted or bare).split():
                return target
    return None


def _verified_digest(body: bytes, header: str | None, what: str) -> str:
    """Return the manifest digest: the header, checked against the body, or the body's sha256."""
    if not header:
        return "sha256:" + hashlib.sha256(body).hexdigest()
    algorithm, _, expected = header.partition(":")
    hasher = DIGEST_ALGORITHMS.get(algorithm)
    if hasher is None:
        raise RegistryError(f"{what}: unsupported digest algorithm in {header!r}")
    if hasher(body).hexdigest() != expected:
        raise RegistryError(f"{what}: Docker-Content-Digest {header} does not match the body")
    return header


# Redirects keep the credentials within their origin, and only a GET or HEAD is redirected
# (utilifex.redirects): urllib's own handler sends Authorization to any host a redirect names.
_OPENER: Final = credential_safe_opener()


def _parse_iso8601(raw: object) -> datetime | None:
    """Parse an image config's `created`; None when it is absent or not a timestamp."""
    if not isinstance(raw, str) or not raw:
        return None
    try:
        parsed = datetime.fromisoformat(raw.replace("Z", "+00:00"))
    except ValueError:
        return None
    return parsed if parsed.tzinfo else parsed.replace(tzinfo=UTC)


@dataclass(frozen=True, slots=True)
class RegistryClient:
    """Small HTTP client for the registry API. Every failure raises RegistryError."""

    base_url: str
    auth_header: str | None = None

    def _url(self, path: str) -> str:
        return self.base_url.rstrip("/") + path

    def _request(self, method: str, url: str, accept: str | None = None) -> Response:
        headers: dict[str, str] = {"User-Agent": "utilifex-registry-cleanup"}
        if self.auth_header:
            headers["Authorization"] = self.auth_header
        if accept:
            headers["Accept"] = accept
        # S310/B310 (a file: or custom scheme): --registry is checked to be http or https in
        # _check_arguments, and next-page links are held to its origin by `_same_origin`.
        req = urllib.request.Request(url, method=method, headers=headers)  # noqa: S310  # nosec B310
        try:
            with _OPENER.open(req, timeout=HTTP_TIMEOUT_S) as resp:
                hdrs = {k.lower(): v for k, v in resp.headers.items()}
                return Response(resp.status, hdrs, resp.read())
        except urllib.error.HTTPError as e:
            hdrs = {k.lower(): v for k, v in (e.headers or {}).items()}
            return Response(e.code, hdrs, e.read() if e.fp else b"")
        except (urllib.error.URLError, OSError) as e:
            raise RegistryError(f"{method} {url}: {e}") from e

    def _same_origin(self, url: str) -> str:
        base = urllib.parse.urlsplit(self.base_url)
        target = urllib.parse.urlsplit(url)
        if (target.scheme, target.netloc) != (base.scheme, base.netloc):
            raise RegistryError(f"next-page link {url} leaves {base.scheme}://{base.netloc}")
        return url

    def _paginate(self, path: str, key: str) -> list[str] | None:
        """Collect `key` across every page; None when the first page is 404."""
        items: list[str] = []
        url: str | None = self._url(path)
        first = True
        while url is not None:
            resp = self._request("GET", url)
            if first and resp.status == HTTPStatus.NOT_FOUND:
                return None
            if resp.status != HTTPStatus.OK:
                raise RegistryError(f"GET {url} returned {resp.status}: {resp.body[:200]!r}")
            items.extend(_string_list(_json_object(resp.body, f"GET {url}"), key, f"GET {url}"))
            link = _next_link(resp.headers.get("link", ""))
            url = self._same_origin(urllib.parse.urljoin(url, link)) if link else None
            first = False
        return items

    def list_repositories(self) -> list[str]:
        """Every repository in `/v2/_catalog`."""
        repos = self._paginate(f"/v2/_catalog?n={PAGE_SIZE}", "repositories")
        if repos is None:
            raise RegistryError("GET /v2/_catalog returned 404: the registry has no catalog API")
        return repos

    def list_tags(self, repo: str) -> list[str] | None:
        """Every tag of `repo`; None when the registry answers 404 (the repository is gone)."""
        return self._paginate(f"/v2/{urllib.parse.quote(repo)}/tags/list?n={PAGE_SIZE}", "tags")

    def fetch_manifest(self, repo: str, reference: str) -> Manifest:
        """GET a manifest by tag or digest, with every manifest and index type accepted."""
        what = f"manifest {repo}:{reference}"
        url = self._url(f"/v2/{urllib.parse.quote(repo)}/manifests/{urllib.parse.quote(reference)}")
        resp = self._request("GET", url, accept=MANIFEST_ACCEPT)
        if resp.status != HTTPStatus.OK:
            raise RegistryError(f"{what}: GET returned {resp.status}")
        digest = _verified_digest(resp.body, resp.headers.get("docker-content-digest"), what)
        if reference.partition(":")[1] and digest != reference:
            raise RegistryError(f"{what}: body digest is {digest}")
        payload = _json_object(resp.body, what)
        media_type = resp.headers.get("content-type", "").split(";")[0].strip()
        if media_type not in INDEX_TYPES | IMAGE_TYPES:
            media_type = str(payload.get("mediaType") or "")
        if media_type not in INDEX_TYPES | IMAGE_TYPES:
            raise RegistryError(f"{what}: unsupported manifest type {media_type or 'unknown'}")
        return Manifest(digest, media_type, payload)

    def image_created(self, repo: str, manifest: Manifest) -> datetime | None:
        """The `created` date in an image manifest's config blob."""
        digest = _as_object(manifest.payload.get("config")).get("digest")
        if not isinstance(digest, str):
            raise RegistryError(f"manifest {repo}@{manifest.digest}: no config digest")
        url = self._url(f"/v2/{urllib.parse.quote(repo)}/blobs/{urllib.parse.quote(digest)}")
        resp = self._request("GET", url)
        if resp.status != HTTPStatus.OK:
            raise RegistryError(f"config {repo}@{digest}: GET returned {resp.status}")
        return _parse_iso8601(_json_object(resp.body, f"config {repo}@{digest}").get("created"))

    def tag_info(self, repo: str, tag: str) -> TagInfo:
        """Resolve a tag to its digest, image date and the digests deleting it would remove."""
        manifest = self.fetch_manifest(repo, tag)
        if manifest.media_type in IMAGE_TYPES:
            created = self.image_created(repo, manifest)
            return TagInfo(tag, manifest.digest, created, frozenset({manifest.digest}))
        children = _index_children(manifest.payload)
        created = None
        if children:
            first = self.fetch_manifest(repo, children[0])
            if first.media_type in INDEX_TYPES:
                raise RegistryError(f"manifest {repo}:{tag}: nested index not handled")
            created = self.image_created(repo, first)
        all_children = _index_children(manifest.payload, platform_only=False)
        return TagInfo(tag, manifest.digest, created, frozenset({manifest.digest, *all_children}))

    def delete_manifest(self, repo: str, digest: str) -> None:
        """DELETE /v2/<repo>/manifests/<digest>."""
        url = self._url(f"/v2/{urllib.parse.quote(repo)}/manifests/{urllib.parse.quote(digest)}")
        resp = self._request("DELETE", url)
        if resp.status in DELETE_ACCEPTED:
            return
        if resp.status in DELETE_DISABLED:
            raise RegistryError(
                f"DELETE {digest} returned {resp.status}: the registry has deletes disabled "
                "(REGISTRY_STORAGE_DELETE_ENABLED=true)"
            )
        raise RegistryError(f"DELETE {digest} returned {resp.status}: {resp.body[:200]!r}")


def _index_children(payload: dict[str, object], *, platform_only: bool = True) -> list[str]:
    """Digests an index lists; with `platform_only`, skip attestation entries (os "unknown")."""
    digests: list[str] = []
    for entry in map(_as_object, _as_list(payload.get("manifests"))):
        digest = entry.get("digest")
        is_unknown = _as_object(entry.get("platform")).get("os") == "unknown"
        if isinstance(digest, str) and not (platform_only and is_unknown):
            digests.append(digest)
    return digests


def _plan(infos: list[TagInfo], policy: Policy) -> tuple[dict[str, list[str]], list[str]]:
    """Split tags into (digest -> tags to delete, kept tags)."""
    kept: list[TagInfo] = []
    aged: list[TagInfo] = []
    for info in infos:
        regex_kept = policy.keep_re is not None and policy.keep_re.search(info.tag)
        if regex_kept or info.created is None:
            kept.append(info)
        else:
            aged.append(info)
    aged.sort(key=lambda i: i.created or policy.cutoff, reverse=True)
    candidates: list[TagInfo] = []
    for position, info in enumerate(aged):
        recent = info.created is not None and info.created >= policy.cutoff
        (kept if position < policy.keep_last or recent else candidates).append(info)
    protected = {digest for info in kept for digest in info.protects}
    to_delete = _empty_digest_map()
    kept_tags = [info.tag for info in kept]
    for info in candidates:
        if info.digest in protected:
            kept_tags.append(info.tag)
        else:
            to_delete.setdefault(info.digest, []).append(info.tag)
    return to_delete, kept_tags


def _read_tags(client: RegistryClient, result: RepoResult) -> list[TagInfo] | None:
    """Every tag's TagInfo, or None after recording why the repository cannot be judged."""
    try:
        tags = client.list_tags(result.repo)
    except RegistryError as e:
        result.errors.append(f"{result.repo}: {e}")
        return None
    if tags is None:
        result.warnings.append(f"{result.repo}: tag list returned 404; the repository is gone")
        return []
    infos: list[TagInfo] = []
    for tag in tags:
        try:
            infos.append(client.tag_info(result.repo, tag))
        except RegistryError as e:
            result.errors.append(f"{result.repo}: {e}")
    if result.errors:
        result.errors.append(f"{result.repo}: a tag could not be read, so nothing was deleted")
        return None
    return infos


def _process_repo(
    client: RegistryClient, repo: str, policy: Policy, apply_changes: bool
) -> RepoResult:
    """Read, plan and (with `apply_changes`) delete in one repository."""
    result = RepoResult(repo=repo)
    infos = _read_tags(client, result)
    if infos is None:
        return result
    to_delete, result.kept = _plan(infos, policy)
    for digest, tags in to_delete.items():
        if not apply_changes:
            result.would_delete.extend(tags)
            logger.info("WOULD-DELETE %s:%s (%s)", repo, ",".join(tags), digest)
            continue
        try:
            client.delete_manifest(repo, digest)
        except RegistryError as e:
            result.errors.append(f"{repo}:{','.join(tags)}: {e}")
            continue
        result.deleted.extend(tags)
        logger.info("DELETED %s:%s (%s)", repo, ",".join(tags), digest)
    return result


def _auth_header(user_pass: str | None, token: str | None) -> str | None:
    """Bearer from REGISTRY_TOKEN, else Basic from user:pass, else anonymous."""
    if token:
        return f"Bearer {token}"
    if user_pass:
        return "Basic " + b64encode(user_pass.encode("utf-8")).decode("ascii")
    return None


def _check_arguments(
    report: Report, path: Path | None, registry: str, keep: str | None, user_pass: str | None
) -> re.Pattern[str] | None:
    """Validate the arguments before any request; return the compiled --keep."""
    url = urllib.parse.urlsplit(registry)
    if url.scheme not in {"http", "https"} or not url.netloc:
        fail(
            report,
            f"--registry must be an http:// or https:// URL, got {registry!r}",
            json_report=path,
        )
    if user_pass is not None and ":" not in user_pass:
        fail(report, "--user / REGISTRY_AUTH must be user:pass", json_report=path)
    if not keep:
        return None
    try:
        return re.compile(keep)
    except re.error as e:
        fail(report, f"invalid --keep regex: {e}", json_report=path)


def _summarise(report: Report, results: Iterable[RepoResult]) -> int:
    """Record counts, errors and warnings; return the number of errors."""
    results = list(results)
    report.set_count("repos_scanned", len(results))
    report.set_count("tags_kept", sum(len(r.kept) for r in results))
    report.set_count("tags_deleted", sum(len(r.deleted) for r in results))
    report.set_count("tags_would_delete", sum(len(r.would_delete) for r in results))
    errors = [e for r in results for e in r.errors]
    report.set_count("errors", len(errors))
    for message in errors:
        record_error(report, message)
    for message in (w for r in results for w in r.warnings):
        logger.warning("%s", message)
        report.add_warning(message)
    return len(errors)


@app.callback(invoke_without_command=True)
def main(  # pyright: ignore[reportUnusedFunction] -- Typer registers it through the decorator
    ctx: typer.Context,
    registry: Annotated[
        str,
        typer.Option("--registry", help="Registry base URL, http:// or https://."),
    ] = "",
    age: Annotated[
        int,
        typer.Option(
            "--age",
            help="Delete tags whose image is older than this many days.",
            min=0,
            max=MAX_DAYS_AGO,
        ),
    ] = DEFAULT_AGE_DAYS,
    keep: Annotated[
        str | None,
        typer.Option("--keep", help="Regex (searched) of tag names to keep regardless of age."),
    ] = None,
    keep_last: Annotated[
        int,
        typer.Option("--keep-last", help="Always keep the N newest tags per repository.", min=0),
    ] = DEFAULT_KEEP_LAST,
    repo_filter: Annotated[
        str | None,
        typer.Option("--repo-filter", help="Only repositories whose name contains this text."),
    ] = None,
    apply_changes: Annotated[
        bool,
        typer.Option("--apply/--no-apply", help="Delete (default: report what would go)."),
    ] = False,
    user_pass: Annotated[
        str | None,
        typer.Option("--user", help="Basic auth user:pass (or set REGISTRY_AUTH)."),
    ] = None,
    dry_run: DryRun = False,
    json_report: JsonReport = None,
    log_level: LogLevel = "INFO",
    show_version: ShowVersion = False,
) -> None:
    """Prune old tags from a Docker Registry v2 / OCI registry (dry-run unless --apply)."""
    del show_version
    prepare_context(
        ctx,
        name="registry-cleanup",
        category="docker",
        dry_run=dry_run,
        json_report=json_report,
        log_level=log_level,
    )
    cli = get_context(ctx)
    report = Report.start("registry-cleanup", "docker")
    effective_apply = apply_changes and not cli.dry_run
    for key, value in {
        "registry": registry,
        "age_days": age,
        "keep": keep or "",
        "keep_last": keep_last,
        "repo_filter": repo_filter or "",
        "apply": effective_apply,
    }.items():
        report.set_param(key, value)
    user_pass = user_pass or os.environ.get("REGISTRY_AUTH")
    keep_re = _check_arguments(report, cli.json_report, registry, keep, user_pass)
    client = RegistryClient(registry, _auth_header(user_pass, os.environ.get("REGISTRY_TOKEN")))
    policy = Policy(datetime.now(UTC) - timedelta(days=age), keep_re, keep_last)
    try:
        repos = client.list_repositories()
    except RegistryError as e:
        fail(report, f"could not list repositories: {e}", json_report=cli.json_report)
    repos = [r for r in repos if not repo_filter or repo_filter in r]
    errors = _summarise(report, (_process_repo(client, r, policy, effective_apply) for r in repos))
    if errors:
        finalize_report(report, "failure", 2, json_report=cli.json_report)
        raise typer.Exit(code=2)
    finalize_report(
        report, "success" if effective_apply else "dry-run", 0, json_report=cli.json_report
    )


if __name__ == "__main__":
    app()
