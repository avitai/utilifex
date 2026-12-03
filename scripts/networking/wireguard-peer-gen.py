#!/usr/bin/env python3
r"""Purpose: generate WireGuard server + per-peer wg-quick configs from TOML.

Tags: wireguard, vpn, wg-quick, networking
Deps-Required: wg
Deps-Optional:
OS: both
Status: held
Held-Reason: `--overwrite` replaces a private key the help says is kept when names differ in case.

Reads a TOML spec describing one server interface and N peers, then
emits:

  - One server config (`<server-name>.conf`) with all peers stanza'd
    in.
  - One per-peer config (`<peer-name>.conf`) with the server as the
    only [Peer].

Keys are generated via `wg genkey` / `wg pubkey`, and every key wg prints
(and every PrivateKey kept from an existing config) must be one WireGuard
key, 32 bytes in base64, before anything is written: wg exiting 0 having
printed nothing or anything else is exit 2. A config that already
exists in the output directory keeps its private key, so a re-run (for
example with --overwrite after adding a peer) leaves every deployed peer
and the server matching. A re-run of the same spec changes nothing. A
run that would change an existing config (a new peer changes the server
config) writes nothing and exits 2 unless --overwrite is given, so the
server config never misses a peer whose config was written. The configs
are written together or not at all: every one is first written in full
beside its destination, so a destination that would be refused (a
directory, a symbolic link) or an unwritable directory stops the run
before any config changes, and if a rename then fails, the configs
already renamed are put back as they were. Every spec
value must be one line without control characters, since wg-quick runs
some config values as shell commands. The output files are mode 0600,
ready to drop into `/etc/wireguard/` (or `~/.config/wireguard/`) and
brought up via `wg-quick up <name>`.

Spec format (`wg.toml`):

    [server]
    name        = "wg0"
    listen_port = 51820
    address     = "10.0.0.1/24"
    dns         = "10.0.0.1"
    endpoint    = "vpn.example.com:51820"
    save_config = true

    [[peer]]
    name        = "alice"
    address     = "10.0.0.2/32"
    allowed_ips = "10.0.0.0/24"

    [[peer]]
    name        = "bob"
    address     = "10.0.0.3/32"
    allowed_ips = "10.0.0.0/24"

Examples:
  wireguard-peer-gen.py --spec wg.toml --output ./out/
  wireguard-peer-gen.py --spec wg.toml --output ./out/ --overwrite
"""

from __future__ import annotations

import base64
import binascii
import contextlib
import shutil
import subprocess
import tomllib
from collections.abc import Generator
from dataclasses import dataclass, field
from pathlib import Path
from typing import IO, Annotated, Final, cast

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
from utilifex.files import input_problem, replace_on_success
from utilifex.log import get_logger
from utilifex.report import Report

logger = get_logger(__name__)

app = build_app(
    name="wireguard-peer-gen",
    category="networking",
    help_text="Generate WireGuard wg-quick configs from a TOML spec.",
)

DEFAULT_LISTEN_PORT: Final = 51820
# A Curve25519 key, private or public, is 32 bytes (wg(8) prints it in base64).
KEY_BYTES: Final = 32
MAX_PORT: Final = 65535
# The lowest code point that is not a C0 control character, and DEL.
FIRST_PRINTABLE: Final = 0x20
DELETE: Final = 0x7F


@dataclass(frozen=True, slots=True)
class ServerSpec:
    """The server interface."""

    name: str
    listen_port: int
    address: str
    dns: str
    endpoint: str
    save_config: bool


@dataclass(frozen=True, slots=True)
class PeerSpec:
    """One peer."""

    name: str
    address: str
    allowed_ips: str


@dataclass(frozen=True, slots=True)
class KeyPair:
    """A WireGuard key pair."""

    private: str
    public: str


def _empty_peers() -> list[PeerSpec]:
    """Typed factory."""
    return []


@dataclass(frozen=True, slots=True)
class Spec:
    """The entire parsed spec."""

    server: ServerSpec
    peers: list[PeerSpec] = field(default_factory=_empty_peers)


@dataclass(frozen=True, slots=True)
class Plan:
    """What a run writes: each config's path and text, split by what is on disk now.

    `previous` holds the text on disk of each changed config, to put back if the run fails.
    """

    new: dict[Path, str]
    changed: dict[Path, str]
    unchanged: list[Path]
    previous: dict[Path, str]


def _str_field(body: dict[str, object], key: str, *, required: bool = True) -> str:
    """Pull `body[key]` as a string; raise if required and missing, or not one line.

    A value is written into a wg-quick config line as is, and wg-quick(8) runs PostUp
    and PreUp values as shell commands: a line break in a value would add a line.
    """
    val = body.get(key)
    if val is None:
        if required:
            msg = f"missing required field: {key}"
            raise ValueError(msg)
        return ""
    if not isinstance(val, str):
        msg = f"field {key} must be a string"
        raise ValueError(msg)
    if any(ord(ch) < FIRST_PRINTABLE or ord(ch) == DELETE for ch in val):
        msg = f"field {key} holds a line break or another control character: {val!r}"
        raise ValueError(msg)
    return val


def _listen_port(body: dict[str, object]) -> int:
    """The server's listen_port: an integer from 1 to 65535, 51820 when absent."""
    port = body.get("listen_port", DEFAULT_LISTEN_PORT)
    if isinstance(port, bool) or not isinstance(port, int) or not 1 <= port <= MAX_PORT:
        msg = f"server.listen_port must be an integer from 1 to {MAX_PORT}, got {port!r}"
        raise ValueError(msg)
    return port


def _save_config(body: dict[str, object]) -> bool:
    """The server's save_config: a TOML boolean, true when absent."""
    value = body.get("save_config", True)
    if not isinstance(value, bool):
        msg = f"server.save_config must be true or false, got {value!r}"
        raise ValueError(msg)
    return value


def _parse_server(raw: dict[str, object]) -> ServerSpec:
    """The [server] table."""
    server_raw = raw.get("server")
    if not isinstance(server_raw, dict):
        msg = "spec must contain a [server] table"
        raise ValueError(msg)
    body = cast("dict[str, object]", server_raw)
    return ServerSpec(
        name=_str_field(body, "name"),
        listen_port=_listen_port(body),
        address=_str_field(body, "address"),
        dns=_str_field(body, "dns", required=False),
        endpoint=_str_field(body, "endpoint"),
        save_config=_save_config(body),
    )


def _parse_peers(raw: dict[str, object]) -> list[PeerSpec]:
    """The [[peer]] tables; at least one."""
    peers_obj = raw.get("peer", [])
    if not isinstance(peers_obj, list):
        msg = "spec [[peer]] entries must be a TOML array"
        raise ValueError(msg)
    peers: list[PeerSpec] = []
    for idx, peer_obj in enumerate(cast("list[object]", peers_obj)):
        if not isinstance(peer_obj, dict):
            msg = f"[[peer]] #{idx} must be a TOML table"
            raise ValueError(msg)
        body = cast("dict[str, object]", peer_obj)
        peers.append(
            PeerSpec(
                name=_str_field(body, "name"),
                address=_str_field(body, "address"),
                allowed_ips=_str_field(body, "allowed_ips"),
            )
        )
    if not peers:
        msg = "spec must contain at least one [[peer]] entry"
        raise ValueError(msg)
    return peers


def _parse_spec(path: Path) -> Spec:
    """Parse the TOML spec into structured form."""
    raw = tomllib.loads(path.read_text(encoding="utf-8"))
    server = _parse_server(raw)
    peers = _parse_peers(raw)
    _check_names([server.name, *(p.name for p in peers)])
    return Spec(server=server, peers=peers)


def _check_names(names: list[str]) -> None:
    """Each name becomes `<name>.conf` in one directory: require plain, unique names."""
    for name in names:
        if not name or name in {".", ".."} or Path(name).name != name:
            msg = f"name {name!r} must be a plain file name"
            raise ValueError(msg)
    duplicates = sorted({name for name in names if names.count(name) > 1})
    if duplicates:
        msg = f"server and peer names must be unique: {', '.join(duplicates)}"
        raise ValueError(msg)


class UnreadableConfigError(Exception):
    """An existing config that is not UTF-8 text, so the run cannot read the key it holds."""


def _read_existing(path: Path) -> str | None:
    """The text of an existing config, None when there is none.

    Raises:
        OSError: The config exists and cannot be read.
        UnreadableConfigError: The config is not UTF-8 text. A UnicodeDecodeError is a
            ValueError, which a failure of key generation also is: this names the config.
    """
    try:
        return path.read_text(encoding="utf-8")
    except FileNotFoundError:
        return None
    except UnicodeDecodeError as e:
        msg = f"{path} is not UTF-8 text: {e.reason} at byte {e.start}"
        raise UnreadableConfigError(msg) from e


def _existing_private_key(path: Path) -> str | None:
    """Return the [Interface] PrivateKey of an existing wg-quick config, else None.

    A PrivateKey line whose value is not a key is a ValueError naming the config: a config
    the run cannot keep the key of is never rewritten with a new one.
    """
    text = _read_existing(path)
    if text is None:
        return None
    in_interface = False
    for raw in text.splitlines():
        line = raw.strip()
        if line.startswith("["):
            in_interface = line == "[Interface]"
            continue
        key, sep, value = line.partition("=")
        if in_interface and sep and key.strip() == "PrivateKey":
            return _key(value.strip(), f"{path}: [Interface] PrivateKey")
    return None


def _is_key(text: str) -> bool:
    """Whether `text` is a WireGuard key as wg(8) prints one: 32 bytes in base64.

    wg(8): "genkey: Generates a random private key in base64"; a Curve25519 key is 32 bytes,
    so its base64 is 44 characters ending in "=". Decoding and encoding again must give
    `text` back, which refuses a key with anything before, after or inside it.
    """
    try:
        decoded = base64.b64decode(text, validate=True)
    except binascii.Error:
        return False
    return len(decoded) == KEY_BYTES and base64.b64encode(decoded).decode("ascii") == text


def _key(text: str, source: str) -> str:
    """`text` with its line ending removed, when it is a WireGuard key; else ValueError.

    The message names `source` and never repeats `text`, which may be most of a private key.
    """
    key = text.removesuffix("\n")
    if not _is_key(key):
        what = "nothing" if not key.strip() else "something that is not a WireGuard key"
        msg = f"{source} gave {what} (a key is 32 bytes in base64, 44 characters ending in '=')"
        raise ValueError(msg)
    return key


def _wg_output(wg: str, command: str, stdin: str | None = None) -> str:
    """The standard output of `wg COMMAND`, which must exit 0."""
    return subprocess.run(  # noqa: S603 - argv list, no shell
        [wg, command],
        check=True,
        input=stdin,
        capture_output=True,
        text=True,
        timeout=5,
    ).stdout


def _generate_keypair(wg: str, private: str | None = None) -> KeyPair:
    """Mint a WG key pair via `wg genkey | wg pubkey`, or derive one from `private`.

    Every key wg prints is checked before it is used: wg exiting 0 having printed nothing, or
    anything but one key, is a ValueError, so no config is ever written with an empty key.
    """
    if private is None:
        private = _key(_wg_output(wg, "genkey"), "wg genkey")
    public = _key(_wg_output(wg, "pubkey", private + "\n"), "wg pubkey")
    return KeyPair(private=private, public=public)


def _write_private(path: Path, text: str) -> None:
    """Write `text` to `path` whole or not at all, readable by the owner only from its first byte.

    `replace_on_success` refuses a `path` that is a symbolic link, so a private key never lands
    wherever a link points.
    """
    with replace_on_success(path, mode=0o600) as handle:
        handle.write(text)


@contextlib.contextmanager
def _staged(path: Path, committed: list[Path]) -> Generator[IO[str]]:
    """`replace_on_success` for `path`, private; append `path` to `committed` once renamed."""
    with replace_on_success(path, mode=0o600) as handle:
        yield handle
    committed.append(path)


def _rollback(committed: list[Path], previous: dict[Path, str]) -> list[str]:
    """Put each renamed config back as it was; return what could not be put back."""
    problems: list[str] = []
    for path in committed:
        try:
            if path in previous:
                _write_private(path, previous[path])
            else:
                path.unlink()
        except OSError as e:
            problems.append(f"{path}: {e}")
    return problems


def _write_together(targets: dict[Path, str], previous: dict[Path, str]) -> None:
    """Write every config or none.

    Each is written whole beside its destination first (a refused destination or a failed
    write ends the run there, with every temporary file removed and no destination touched);
    then all are renamed. If a rename fails, the later ones are not made and the configs
    already renamed are put back, so the server config and the peer configs never disagree.

    An interruption (`utilifex.cli.Interrupted`, a SIGHUP, SIGINT or SIGTERM) between two
    renames is handled the same way: the configs already renamed are put back, and every
    staged file, each private (0600) from its creation, is removed as its block unwinds.

    Raises:
        OSError: A config could not be written; the message says what was put back.
    """
    committed: list[Path] = []
    try:
        with contextlib.ExitStack() as stack:
            for path, text in targets.items():
                stack.enter_context(_staged(path, committed)).write(text)
    except OSError as e:
        problems = _rollback(committed, previous)
        if problems:
            msg = f"{e}; and could not put back: {'; '.join(problems)}"
        elif committed:
            msg = f"{e}; the {len(committed)} config(s) already renamed were put back"
        else:
            msg = f"{e}; nothing was written"
        raise OSError(msg) from e
    # Not an error: the run is ending (an interruption), and the set must not stay half made.
    except BaseException:
        for problem in _rollback(committed, previous):
            logger.error("could not put back %s", problem)
        raise


def _render_server_conf(
    server: ServerSpec,
    server_kp: KeyPair,
    peer_kps: list[tuple[PeerSpec, KeyPair]],
) -> str:
    """Render the server-side wg-quick config."""
    lines: list[str] = [
        "[Interface]",
        f"PrivateKey = {server_kp.private}",
        f"Address = {server.address}",
        f"ListenPort = {server.listen_port}",
        f"SaveConfig = {'true' if server.save_config else 'false'}",
        "",
    ]
    for peer, kp in peer_kps:
        lines.extend(
            [
                f"# {peer.name}",
                "[Peer]",
                f"PublicKey = {kp.public}",
                f"AllowedIPs = {peer.address}",
                "",
            ]
        )
    return "\n".join(lines)


def _render_peer_conf(
    server: ServerSpec,
    server_kp: KeyPair,
    peer: PeerSpec,
    peer_kp: KeyPair,
) -> str:
    """Render one peer's wg-quick config."""
    lines: list[str] = [
        "[Interface]",
        f"PrivateKey = {peer_kp.private}",
        f"Address = {peer.address}",
    ]
    if server.dns:
        lines.append(f"DNS = {server.dns}")
    lines.extend(
        [
            "",
            f"# server: {server.name}",
            "[Peer]",
            f"PublicKey = {server_kp.public}",
            f"AllowedIPs = {peer.allowed_ips}",
            f"Endpoint = {server.endpoint}",
            "PersistentKeepalive = 25",
            "",
        ]
    )
    return "\n".join(lines)


def _render_all(spec: Spec, output: Path, wg: str) -> dict[Path, str]:
    """Every config's path and text, keeping each private key a config already holds."""
    server_path = output / f"{spec.server.name}.conf"
    server_kp = _generate_keypair(wg, _existing_private_key(server_path))
    peer_kps = [
        (p, _generate_keypair(wg, _existing_private_key(output / f"{p.name}.conf")))
        for p in spec.peers
    ]
    rendered = {server_path: _render_server_conf(spec.server, server_kp, peer_kps)}
    for peer, kp in peer_kps:
        rendered[output / f"{peer.name}.conf"] = _render_peer_conf(spec.server, server_kp, peer, kp)
    return rendered


def _plan(rendered: dict[Path, str]) -> Plan:
    """Sort the configs by how they compare with what is on disk."""
    new: dict[Path, str] = {}
    changed: dict[Path, str] = {}
    unchanged: list[Path] = []
    previous: dict[Path, str] = {}
    for path, text in rendered.items():
        current = _read_existing(path)
        if current is None:
            new[path] = text
        elif current == text:
            unchanged.append(path)
        else:
            changed[path] = text
            previous[path] = current
    return Plan(new=new, changed=changed, unchanged=unchanged, previous=previous)


def _load_spec(spec: Path, report: Report, json_report: Path | None) -> Spec:
    """Parse the spec, or end the run with status 2."""
    if (problem := input_problem(spec)) is not None:
        fail(report, f"spec file {spec}: {problem}", json_report=json_report)
    try:
        return _parse_spec(spec)
    except (tomllib.TOMLDecodeError, ValueError, OSError) as e:
        fail(report, f"could not parse spec: {e}", json_report=json_report)


def _make_plan(parsed: Spec, output: Path, report: Report, json_report: Path | None) -> Plan:
    """Render every config and compare it with the disk, or end the run with status 2."""
    wg = shutil.which("wg")
    if wg is None:
        fail(report, "wg not installed (install wireguard-tools)", json_report=json_report)
    try:
        return _plan(_render_all(parsed, output, wg))
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired, ValueError) as e:
        fail(report, f"key generation failed: {e}", json_report=json_report)
    except (OSError, UnreadableConfigError) as e:
        fail(
            report,
            f"could not read an existing config under {output}: {e}",
            json_report=json_report,
        )


def _write_plan(plan: Plan, output: Path, report: Report, json_report: Path | None) -> int:
    """Write the new and changed configs, all or none; return how many were written."""
    targets = {**plan.new, **plan.changed}
    try:
        output.mkdir(parents=True, exist_ok=True)
        _write_together(targets, plan.previous)
    except OSError as e:
        fail(report, f"could not write under {output}: {e}", json_report=json_report)
    for path in targets:
        logger.info("wrote %s", path)
    for path in plan.unchanged:
        logger.info("unchanged: %s", path)
    return len(targets)


@app.callback(invoke_without_command=True)
def main(  # pyright: ignore[reportUnusedFunction] -- Typer registers it through the decorator
    ctx: typer.Context,
    spec: Annotated[
        Path,
        typer.Option("--spec", "-s", help="Path to the TOML spec."),
    ] = Path("wg.toml"),
    output: Annotated[
        Path,
        typer.Option("--output", "-o", help="Output directory for generated configs."),
    ] = Path("."),
    overwrite: Annotated[
        bool,
        typer.Option(
            "--overwrite/--no-overwrite",
            help=(
                "Rewrite existing configs that differ from the spec (private keys are "
                "kept). Without it, a run that would change one writes nothing and exits 2."
            ),
        ),
    ] = False,
    dry_run: DryRun = False,
    json_report: JsonReport = None,
    log_level: LogLevel = "INFO",
    show_version: ShowVersion = False,
) -> None:
    """Generate WireGuard server + per-peer wg-quick configs from TOML."""
    del show_version
    prepare_context(
        ctx,
        name="wireguard-peer-gen",
        category="networking",
        dry_run=dry_run,
        json_report=json_report,
        log_level=log_level,
    )
    cli = get_context(ctx)
    report = Report.start("wireguard-peer-gen", "networking")
    report.set_param("spec", str(spec))
    report.set_param("output", str(output))
    report.set_param("overwrite", overwrite)
    report.set_param("dry_run", cli.dry_run)

    parsed = _load_spec(spec, report, cli.json_report)
    report.set_param("server_name", parsed.server.name)
    report.set_param("peer_count", str(len(parsed.peers)))

    if cli.dry_run:
        logger.info(
            "DRY-RUN: would generate %s.conf + %d peer config(s) under %s",
            parsed.server.name,
            len(parsed.peers),
            output,
        )
        finalize_report(report, "dry-run", 0, json_report=cli.json_report)
        return

    plan = _make_plan(parsed, output, report, cli.json_report)
    if plan.changed and not overwrite:
        names = ", ".join(sorted(p.name for p in plan.changed))
        fail(
            report,
            f"would change {names}; nothing written: re-run with --overwrite "
            "(existing private keys are kept)",
            json_report=cli.json_report,
        )
    written = _write_plan(plan, output, report, cli.json_report)
    report.set_count("written", written)
    report.set_count("unchanged", len(plan.unchanged))
    finalize_report(report, "success", 0, json_report=cli.json_report)


if __name__ == "__main__":
    app()
