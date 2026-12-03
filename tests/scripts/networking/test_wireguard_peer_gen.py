"""Tests for `scripts/networking/wireguard-peer-gen.py`, through its command line."""

from __future__ import annotations

import base64
import hashlib
import importlib.util
import json
import os
import signal
import stat
import subprocess
import sys
from pathlib import Path
from types import ModuleType
from typing import cast

import pytest
from typer.testing import CliRunner

from script_runner import run_script, stand_in, tree_snapshot
from utilifex.cli import Interrupted

REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPT_PATH = REPO_ROOT / "scripts" / "networking" / "wireguard-peer-gen.py"

SERVER = (
    "[server]\n"
    'name = "wg0"\n'
    "listen_port = 51820\n"
    'address = "10.42.0.1/24"\n'
    'dns = "10.42.0.1"\n'
    'endpoint = "vpn.example.com:51820"\n'
)


def _peer(name: str, address: str, allowed_ips: str = "10.42.0.0/24") -> str:
    return f'\n[[peer]]\nname = "{name}"\naddress = "{address}"\nallowed_ips = "{allowed_ips}"\n'


def _spec_text(extra_peers: int = 0) -> str:
    body = SERVER + _peer("alice", "10.42.0.2/32")
    for i in range(extra_peers):
        body += _peer(f"extra-{i}", f"10.42.0.{10 + i}/32")
    return body


def _public_of(private: str) -> str:
    """The public key the stand-in `wg pubkey` derives from `private`: 32 bytes, in base64."""
    return base64.b64encode(hashlib.sha256(private.encode()).digest()).decode()


def _fake_wg(
    tmp_path: Path, *, genkey: str | None = None, pubkey: str | None = None
) -> dict[str, str]:
    """Put a stand-in `wg` first on PATH and return the environment that uses it.

    `wg genkey` prints a new key on every call, 32 bytes in base64 as the real one does;
    `wg pubkey` derives a public key from the private key on stdin (`_public_of`), so a key
    pair can be checked for consistency. `genkey` or `pubkey`, when given, is printed in
    place of the key, as is, and the stand-in still exits 0.
    """
    bin_dir = tmp_path / "bin"
    counter = tmp_path / "wg-counter"
    stand_in(
        bin_dir,
        "wg",
        "import base64, hashlib, pathlib, sys\n"
        f"counter = pathlib.Path({str(counter)!r})\n"
        "if sys.argv[1] == 'genkey':\n"
        "    n = int(counter.read_text()) + 1 if counter.exists() else 1\n"
        "    counter.write_text(str(n))\n"
        f"    override = {genkey!r}\n"
        "    key = base64.b64encode(bytes([n]) * 32).decode() + '\\n'\n"
        "elif sys.argv[1] == 'pubkey':\n"
        "    private = sys.stdin.read().strip()\n"
        f"    override = {pubkey!r}\n"
        "    key = base64.b64encode(hashlib.sha256(private.encode()).digest()).decode() + '\\n'\n"
        "else:\n"
        "    sys.exit(1)\n"
        "sys.stdout.write(key if override is None else override)\n",
    )
    return {**os.environ, "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}"}


def _conf_value(path: Path, section: str, key: str) -> str:
    """The first `key = value` under `[section]` in a wg-quick config."""
    current = ""
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if line.startswith("["):
            current = line
            continue
        name, sep, value = line.partition("=")
        if current == f"[{section}]" and sep and name.strip() == key:
            return value.strip()
    msg = f"{key} not found under [{section}] in {path}"
    raise AssertionError(msg)


def _conf_values(path: Path, key: str) -> list[str]:
    """Every value of `key` in a wg-quick config, in order."""
    values: list[str] = []
    for raw in path.read_text(encoding="utf-8").splitlines():
        name, sep, value = raw.strip().partition("=")
        if sep and name.strip() == key:
            values.append(value.strip())
    return values


def _generate(
    tmp_path: Path,
    spec_text: str,
    *args: str,
    genkey: str | None = None,
    pubkey: str | None = None,
) -> tuple[subprocess.CompletedProcess[str], Path, dict[str, object]]:
    """Run the script with a stand-in wg on `spec_text`; return the result, out dir, report."""
    env = _fake_wg(tmp_path, genkey=genkey, pubkey=pubkey)
    spec = tmp_path / "wg.toml"
    spec.write_text(spec_text, encoding="utf-8")
    out = tmp_path / "out"
    report = tmp_path / "r.json"
    result = run_script(
        SCRIPT_PATH,
        "--spec",
        str(spec),
        "--output",
        str(out),
        "--json-report",
        str(report),
        *args,
        env=env,
    )
    payload: dict[str, object] = (
        json.loads(report.read_text(encoding="utf-8")) if report.exists() else {}
    )
    return result, out, payload


def _errors(payload: dict[str, object]) -> str:
    errors = payload.get("errors", [])
    assert isinstance(errors, list)
    return "\n".join(str(e) for e in cast("list[object]", errors))


def test_a_spec_with_several_peers_writes_one_config_each(tmp_path: Path) -> None:
    result, out, _ = _generate(tmp_path, _spec_text(extra_peers=3))
    assert result.returncode == 0, result.stderr
    assert sorted(p.name for p in out.iterdir()) == [
        "alice.conf",
        "extra-0.conf",
        "extra-1.conf",
        "extra-2.conf",
        "wg0.conf",
    ]
    assert len(_conf_values(out / "wg0.conf", "PublicKey")) == 4


def test_the_server_config_lists_each_peer_with_its_key_and_address(tmp_path: Path) -> None:
    result, out, _ = _generate(tmp_path, _spec_text())
    assert result.returncode == 0, result.stderr
    alice_private = _conf_value(out / "alice.conf", "Interface", "PrivateKey")
    assert _conf_value(out / "wg0.conf", "Peer", "PublicKey") == _public_of(alice_private)
    assert _conf_value(out / "wg0.conf", "Peer", "AllowedIPs") == "10.42.0.2/32"
    assert _conf_value(out / "wg0.conf", "Interface", "ListenPort") == "51820"


def test_a_peer_config_points_at_the_server(tmp_path: Path) -> None:
    result, out, _ = _generate(tmp_path, _spec_text())
    assert result.returncode == 0, result.stderr
    server_private = _conf_value(out / "wg0.conf", "Interface", "PrivateKey")
    assert _conf_value(out / "alice.conf", "Peer", "PublicKey") == _public_of(server_private)
    assert _conf_value(out / "alice.conf", "Peer", "Endpoint") == "vpn.example.com:51820"
    assert _conf_value(out / "alice.conf", "Peer", "PersistentKeepalive") == "25"
    assert _conf_value(out / "alice.conf", "Interface", "DNS") == "10.42.0.1"


@pytest.mark.parametrize(
    ("spec_text", "message"),
    [
        ('# no server block\n[[peer]]\nname="x"\n', "[server]"),
        ('[server]\nname = "wg0"\naddress = "10.0.0.1/24"\nendpoint = "x:1"\n', "peer"),
        (SERVER + '\n[[peer]]\nname = "alice"\n', "missing required field: address"),
        (SERVER + _peer("wg0", "10.42.0.9/32"), "unique"),
        (_spec_text() + _peer("alice", "10.42.0.9/32"), "unique"),
        (SERVER + _peer("../escape", "10.42.0.9/32"), "file name"),
        ("[server\n", "could not parse spec"),
    ],
)
def test_a_bad_spec_exits_2_naming_the_problem(
    tmp_path: Path, spec_text: str, message: str
) -> None:
    result, out, payload = _generate(tmp_path, spec_text)
    assert result.returncode == 2
    assert message in _errors(payload)
    assert not out.exists()


@pytest.mark.parametrize(
    "line",
    [
        'address = "10.42.0.2/32\\nPostUp = touch /tmp/pwned"',
        'allowed_ips = "10.42.0.0/24\\rPostUp = id"',
        'name = "alice\\u0000"',
    ],
)
def test_a_value_with_a_line_break_or_control_character_is_refused(
    tmp_path: Path, line: str
) -> None:
    # wg-quick(8) runs PostUp as a shell command: a value that ends a line would add one.
    key = line.split(" ", 1)[0]
    body = SERVER + "\n[[peer]]\n" + line + "\n"
    for default in ('name = "alice"', 'address = "10.42.0.2/32"', 'allowed_ips = "10.42.0.0/24"'):
        if not default.startswith(key):
            body += default + "\n"
    result, out, payload = _generate(tmp_path, body)
    assert result.returncode == 2
    assert "control character" in _errors(payload)
    assert not out.exists()


@pytest.mark.parametrize(
    ("setting", "message"),
    [
        ("listen_port = 0", "listen_port"),
        ("listen_port = 70000", "listen_port"),
        ("listen_port = true", "listen_port"),
        ('save_config = "false"', "save_config"),
    ],
)
def test_a_server_setting_of_the_wrong_type_or_range_exits_2(
    tmp_path: Path, setting: str, message: str
) -> None:
    key = setting.split(" ", 1)[0]
    server = (
        "".join(line + "\n" for line in SERVER.splitlines() if not line.startswith(key))
        + setting
        + "\n"
    )
    result, _, payload = _generate(tmp_path, server + _peer("alice", "10.42.0.2/32"))
    assert result.returncode == 2
    assert message in _errors(payload)


# wg(8): "genkey: Generates a random private key in base64"; "pubkey: Calculates a public key
# and prints it in base64". A Curve25519 key is 32 bytes, so its base64 is 44 characters
# ending in "=". Anything else from wg is not a key, and no config may be written with it.
_NOT_A_KEY = [
    pytest.param("", id="nothing"),
    pytest.param("\n", id="an-empty-line"),
    pytest.param("not-a-key\n", id="not-base64"),
    pytest.param(base64.b64encode(b"\x01" * 31).decode() + "\n", id="31-bytes"),
    pytest.param(base64.b64encode(b"\x01" * 33).decode() + "\n", id="33-bytes"),
    pytest.param(base64.b64encode(b"\x01" * 32).decode() * 2 + "\n", id="two-keys-on-one-line"),
]


@pytest.mark.parametrize("printed", _NOT_A_KEY)
def test_wg_genkey_printing_no_key_writes_nothing_and_exits_2(tmp_path: Path, printed: str) -> None:
    result, out, payload = _generate(tmp_path, _spec_text(), genkey=printed)
    assert result.returncode == 2, result.stderr
    assert "wg genkey" in _errors(payload)
    assert "Traceback" not in result.stderr
    assert not out.exists()


@pytest.mark.parametrize("printed", _NOT_A_KEY)
def test_wg_pubkey_printing_no_key_writes_nothing_and_exits_2(tmp_path: Path, printed: str) -> None:
    result, out, payload = _generate(tmp_path, _spec_text(), pubkey=printed)
    assert result.returncode == 2, result.stderr
    assert "wg pubkey" in _errors(payload)
    assert "Traceback" not in result.stderr
    assert not out.exists()


def test_an_existing_config_whose_private_key_is_not_a_key_exits_2_naming_it(
    tmp_path: Path,
) -> None:
    out = tmp_path / "out"
    out.mkdir()
    (out / "alice.conf").write_text("[Interface]\nPrivateKey = \n", encoding="utf-8")
    before = tree_snapshot(out)
    result, _, payload = _generate(tmp_path, _spec_text(), "--overwrite")
    assert result.returncode == 2, result.stderr
    assert "alice.conf" in _errors(payload)
    assert "PrivateKey" in _errors(payload)
    assert tree_snapshot(out) == before


def test_an_existing_config_that_is_not_utf8_exits_2_naming_it_as_unreadable(
    tmp_path: Path,
) -> None:
    # Not a failure of key generation: the run could not read a config it would keep a key of.
    out = tmp_path / "out"
    out.mkdir()
    (out / "alice.conf").write_bytes(b"[Interface]\nPrivateKey = \xff\xfe\n")
    before = tree_snapshot(out)
    result, _, payload = _generate(tmp_path, _spec_text(), "--overwrite")
    assert result.returncode == 2, result.stderr
    assert "could not read an existing config" in _errors(payload)
    assert "alice.conf" in _errors(payload)
    assert "key generation failed" not in _errors(payload)
    assert "Traceback" not in result.stderr
    assert tree_snapshot(out) == before


def test_save_config_false_is_written_false(tmp_path: Path) -> None:
    result, out, _ = _generate(
        tmp_path, SERVER + "save_config = false\n" + _peer("alice", "10.42.0.2/32")
    )
    assert result.returncode == 0, result.stderr
    assert _conf_value(out / "wg0.conf", "Interface", "SaveConfig") == "false"


def test_help_exits_zero() -> None:
    result = run_script(SCRIPT_PATH, "--help")
    assert result.returncode == 0
    assert "wireguard" in result.stdout.lower()


def test_missing_spec_errors(tmp_path: Path) -> None:
    result = run_script(SCRIPT_PATH, "--spec", str(tmp_path / "missing.toml"))
    assert result.returncode == 2


def test_dry_run_skips_wg_invocations(tmp_path: Path) -> None:
    result, out, payload = _generate(tmp_path, _spec_text(), "--dry-run")
    assert result.returncode == 0, result.stderr
    assert payload["status"] == "dry-run"
    params = payload["params"]
    assert isinstance(params, dict)
    assert params["peer_count"] == "1"  # pyright: ignore[reportUnknownMemberType]
    assert not (tmp_path / "wg-counter").exists()
    assert not out.exists()


def test_rerun_keeps_the_server_key_so_existing_peers_still_match(tmp_path: Path) -> None:
    first, out, _ = _generate(tmp_path, _spec_text())
    assert first.returncode == 0, first.stderr
    server_private = _conf_value(out / "wg0.conf", "Interface", "PrivateKey")
    alice_private = _conf_value(out / "alice.conf", "Interface", "PrivateKey")

    second, _, _ = _generate(tmp_path, _spec_text(extra_peers=1), "--overwrite")
    assert second.returncode == 0, second.stderr

    assert _conf_value(out / "wg0.conf", "Interface", "PrivateKey") == server_private
    assert _conf_value(out / "alice.conf", "Interface", "PrivateKey") == alice_private
    server_public = _public_of(server_private)
    assert _conf_value(out / "alice.conf", "Peer", "PublicKey") == server_public
    assert _conf_value(out / "extra-0.conf", "Peer", "PublicKey") == server_public
    assert len(_conf_values(out / "wg0.conf", "PublicKey")) == 2


def test_a_rerun_of_the_same_spec_changes_nothing_and_exits_0(tmp_path: Path) -> None:
    first, out, _ = _generate(tmp_path, _spec_text())
    assert first.returncode == 0, first.stderr
    before = {p.name: p.read_text(encoding="utf-8") for p in out.iterdir()}
    second, _, payload = _generate(tmp_path, _spec_text())
    assert second.returncode == 0, second.stderr
    assert {p.name: p.read_text(encoding="utf-8") for p in out.iterdir()} == before
    counts = payload["counts"]
    assert isinstance(counts, dict)
    assert counts["unchanged"] == 2  # pyright: ignore[reportUnknownMemberType]


def test_a_new_peer_without_overwrite_writes_nothing_and_exits_2(tmp_path: Path) -> None:
    # The server config must list every peer: a run that would leave the new peer out of it
    # refuses before writing anything, and names the file that needs --overwrite.
    first, out, _ = _generate(tmp_path, _spec_text())
    assert first.returncode == 0, first.stderr
    server_before = (out / "wg0.conf").read_text(encoding="utf-8")

    second, _, payload = _generate(tmp_path, _spec_text(extra_peers=1))
    assert second.returncode == 2
    assert "wg0.conf" in _errors(payload)
    assert "--overwrite" in _errors(payload)
    assert (out / "wg0.conf").read_text(encoding="utf-8") == server_before
    assert not (out / "extra-0.conf").exists()


def test_an_existing_config_it_cannot_read_exits_2_with_a_report(tmp_path: Path) -> None:
    out = tmp_path / "out"
    out.mkdir()
    # A directory where a config should be: unreadable as a file, for root as for anyone.
    (out / "alice.conf").mkdir()
    result, _, payload = _generate(tmp_path, _spec_text())
    assert result.returncode == 2
    assert "Traceback" not in result.stderr
    assert "alice.conf" in _errors(payload)
    assert not (out / "wg0.conf").exists()


def test_an_output_path_that_is_a_file_exits_2_with_a_report(tmp_path: Path) -> None:
    (tmp_path / "out").write_text("not a directory\n", encoding="utf-8")
    result, _, payload = _generate(tmp_path, _spec_text())
    assert result.returncode == 2
    assert "Traceback" not in result.stderr
    assert "out" in _errors(payload)


def _load_script_module(monkeypatch: pytest.MonkeyPatch) -> ModuleType:
    spec = importlib.util.spec_from_file_location("wireguard_peer_gen", SCRIPT_PATH)
    assert spec is not None
    assert spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    # dataclasses look their module up in sys.modules while the class is built.
    monkeypatch.setitem(sys.modules, "wireguard_peer_gen", module)
    spec.loader.exec_module(module)
    return module


def test_configs_holding_private_keys_are_never_readable_by_others(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    mod = _load_script_module(monkeypatch)
    env = _fake_wg(tmp_path)
    monkeypatch.setenv("PATH", env["PATH"])

    # Without the final chmod, the mode the file was created with is what remains.
    def keep_mode(self: Path, mode: int) -> None:
        del self, mode

    monkeypatch.setattr(Path, "chmod", keep_mode)
    old_umask = os.umask(0o022)
    try:
        spec = tmp_path / "wg.toml"
        spec.write_text(_spec_text(), encoding="utf-8")
        out = tmp_path / "out"
        result = CliRunner().invoke(mod.app, ["--spec", str(spec), "--output", str(out)])
    finally:
        os.umask(old_umask)
    assert result.exit_code == 0, result.output
    for conf in ("wg0.conf", "alice.conf"):
        assert stat.S_IMODE((out / conf).stat().st_mode) == 0o600


def test_a_config_that_is_a_symbolic_link_is_refused_never_written_through(
    tmp_path: Path,
) -> None:
    # os.open(path, O_WRONLY | O_CREAT | O_TRUNC) follows the link and would write the private
    # key wherever it points.
    first, out, _ = _generate(tmp_path, _spec_text())
    assert first.returncode == 0, first.stderr
    elsewhere = tmp_path / "elsewhere.conf"
    elsewhere.write_text((out / "wg0.conf").read_text(encoding="utf-8"), encoding="utf-8")
    before = elsewhere.read_text(encoding="utf-8")
    (out / "wg0.conf").unlink()
    (out / "wg0.conf").symlink_to(elsewhere)

    second, _, payload = _generate(tmp_path, _spec_text(extra_peers=1), "--overwrite")

    assert second.returncode == 2
    assert "Traceback" not in second.stderr
    assert "symbolic link" in _errors(payload)
    assert elsewhere.read_text(encoding="utf-8") == before
    assert (out / "wg0.conf").is_symlink()


def test_a_refused_last_destination_writes_no_config_at_all(tmp_path: Path) -> None:
    # Written one at a time, the server config and the first peers would land before the last
    # destination is refused, leaving wg0.conf naming a peer whose config is never written.
    out = tmp_path / "out"
    out.mkdir()
    (out / "extra-1.conf").symlink_to(tmp_path / "nowhere.conf")
    result, _, payload = _generate(tmp_path, _spec_text(extra_peers=2))
    assert result.returncode == 2
    assert "Traceback" not in result.stderr
    assert sorted(p.name for p in out.iterdir()) == ["extra-1.conf"]
    assert "extra-1.conf" in _errors(payload)
    assert "nothing was written" in _errors(payload)
    assert not (tmp_path / "nowhere.conf").exists()


def test_a_failed_rename_puts_back_the_configs_already_renamed(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    first, out, _ = _generate(tmp_path, _spec_text())
    assert first.returncode == 0, first.stderr
    before = {p.name: p.read_text(encoding="utf-8") for p in out.iterdir()}

    mod = _load_script_module(monkeypatch)
    monkeypatch.setenv("PATH", _fake_wg(tmp_path)["PATH"])
    real_replace = Path.replace
    renamed: list[str] = []

    # The second rename fails, once, as a rename over a destination that became a directory
    # does; the renames of the rollback succeed.
    def failing_replace(self: Path, target: Path) -> Path:
        renamed.append(Path(target).name)
        if len(renamed) == 2:  # noqa: PLR2004 - the second rename of the run
            msg = f"rename refused: {target}"
            raise OSError(msg)
        return real_replace(self, target)

    monkeypatch.setattr(Path, "replace", failing_replace)
    spec = tmp_path / "wg.toml"
    spec.write_text(_spec_text(extra_peers=1), encoding="utf-8")
    result = CliRunner().invoke(mod.app, ["--spec", str(spec), "--output", str(out), "--overwrite"])
    monkeypatch.setattr(Path, "replace", real_replace)

    assert result.exit_code == 2, result.output
    assert {p.name: p.read_text(encoding="utf-8") for p in out.iterdir()} == before
    assert "put back" in result.output


@pytest.mark.parametrize(
    "args",
    [
        ["--spec", "{long}"],
    ],
    ids=["spec"],
)
def test_a_path_too_long_for_the_system_is_named_not_a_traceback(
    tmp_path: Path, args: list[str]
) -> None:
    # stat(2) fails with ENAMETOOLONG past NAME_MAX; Path.is_file() raises it rather than
    # answering False, so the run must catch it rather than end in a traceback.
    inventory = tmp_path / "hosts.ini"
    inventory.write_text("[all]\nlocalhost\n", encoding="utf-8")
    long = str(tmp_path / ("a" * 5000))
    argv = [arg.format(long=long, inv=inventory) for arg in args]
    env = {**os.environ, "XDG_STATE_HOME": str(tmp_path / "state")}
    done = run_script(SCRIPT_PATH, *argv, env=env)
    assert done.returncode == 2, done.stderr
    assert "File name too long" in done.stderr
    assert "internal error" not in done.stderr
    assert "Traceback" not in done.stderr


def test_an_interruption_between_renames_puts_back_the_configs_already_renamed(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    # SIGTERM or SIGHUP arrives as utilifex.cli.Interrupted, a BaseException: the set of
    # configs is still written all or none, and no temporary file holding a key stays behind.
    module = _load_script_module(monkeypatch)
    first, second = tmp_path / "wg0.conf", tmp_path / "peer.conf"
    first.write_text("old server", encoding="utf-8")
    renames: list[Path] = []
    real_replace = Path.replace

    def replace(self: Path, target: Path) -> Path:
        renames.append(Path(target))
        if len(renames) == 2:
            raise Interrupted(signal.SIGTERM)
        return real_replace(self, target)

    monkeypatch.setattr(Path, "replace", replace)
    write_together = module._write_together  # noqa: SLF001 - the unit under test
    with pytest.raises(Interrupted):
        write_together({first: "new server", second: "new peer"}, {first: "old server"})
    monkeypatch.setattr(Path, "replace", real_replace)
    assert first.read_text(encoding="utf-8") == "old server"
    assert not second.exists()
    assert sorted(p.name for p in tmp_path.iterdir()) == ["wg0.conf"]


def test_a_staged_config_is_private_from_its_first_byte(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    module = _load_script_module(monkeypatch)
    target = tmp_path / "wg0.conf"
    seen: list[int] = []
    staged = module._staged  # noqa: SLF001 - the unit under test
    with staged(target, []) as handle:
        seen.append(stat.S_IMODE(os.fstat(handle.fileno()).st_mode))
        handle.write("PrivateKey = x\n")
    assert seen == [0o600]


def test_dry_run_writes_no_config_and_changes_nothing(tmp_path: Path) -> None:
    out = tmp_path / "out"
    out.mkdir()
    (out / "wg0.conf").write_text("old\n", encoding="utf-8")
    before = tree_snapshot(out)
    result, _, _ = _generate(tmp_path, _spec_text(), "--dry-run", "--overwrite")
    assert result.returncode == 0, result.stderr
    assert tree_snapshot(out) == before
