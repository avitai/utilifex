"""Tests for `utilifex.portable`."""

from __future__ import annotations

import re
import subprocess
from pathlib import Path

import pytest

from utilifex import portable

REPO_ROOT = Path(__file__).resolve().parents[2]


def test_have_returns_true_for_known_command() -> None:
    assert portable.have("ls")


def test_have_returns_false_for_missing_command() -> None:
    assert not portable.have("absolutely_does_not_exist_12345_xyz")


def test_require_returns_path_when_present() -> None:
    result = portable.require("ls")
    assert isinstance(result, Path)
    assert result.is_file() or result.is_symlink()


def test_require_raises_when_missing() -> None:
    with pytest.raises(FileNotFoundError, match="not found"):
        portable.require("absolutely_does_not_exist_12345_xyz", "test hint")


def test_now_iso_format() -> None:
    iso = portable.now_iso()
    assert re.match(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$", iso) is not None


def test_now_epoch_is_int() -> None:
    epoch = portable.now_epoch()
    assert isinstance(epoch, int)
    assert epoch > 1_000_000_000


def test_os_kind_returns_known_value() -> None:
    assert portable.os_kind() in ("linux", "darwin", "bsd", "windows", "unknown")


def test_is_local_recognizes_local_paths() -> None:
    assert portable.is_local("/foo/bar")
    assert portable.is_local("relative/path")


def test_is_local_recognizes_remote_paths() -> None:
    assert not portable.is_local("user@host:/foo")
    assert not portable.is_local("host:/foo")


# rsync(1), GENERAL: the remote-shell transport "is used whenever the source or destination path
# contains a single colon (:) separator after a host specification"; rclone(1), "Syntax of
# remote paths" and "Valid remote names" ("May only contain 0-9, A-Z, a-z, _, -, . and space"):
# no remote name holds a "/". Measured with rsync 3.2.8 and rclone 1.60.1: a "/" before the first
# colon makes a path local, a colon with no "/" before it makes it remote.
LOCAL_PATHS = ("./d:1", "/abs/d:1", "/abs/d:1/sub", "a/b:c", "./a:b", "plain", "")
REMOTE_PATHS = (
    "d:1",
    "host:/x",
    "user@host:x",
    "[::1]:x",
    "host::module",
    "remote:bucket/dir",
    ":sftp:dir",
    "rsync://host/module",
    "sftp://user@host//srv",
    "-oProxyCommand=x:/y",
)
ACCEPTED_REMOTES = (
    "host:/x",
    "user@host.example.org:x",
    "[::1]:x",
    "user@[fe80::1%eth0]:x",
    "host::module",
    "rsync://host/module",
    "sftp:user@host:/srv/repo",
    "sftp://user@host:2222//srv/repo",
    "ssh://user@host:22/~/repo",
    "rest:https://host:8000/",
    "s3:s3.amazonaws.com/bucket",
    "remote,opt=x:dir",
    ":sftp,host=example.org:dir",
    "rclone:remote:dir",
    "rclone:/local",
    # rclone docs, "Valid remote names": "May contain number, letter, _, -, . and space", "May
    # not start with - or space", "May not end with space". A name that may be an rclone remote
    # (no user, no brackets) may hold a space inside it.
    "off site:bucket",
    "a b  c:x",
    "off site,opt=x:dir",
    "rclone:off site:dir",
)
DASHED_REMOTES = (
    "-oProxyCommand=touch M:/x",
    "-oProxyCommand=x@host:/y",
    "user@-oX:/y",
    "sftp:-oProxyCommand=x:/repo",
    "sftp:-oX@host:/repo",
    "sftp://-oX/repo",
    "ssh://u@-oX:22/r",
    "rclone:-x:dir",
    "-remote:dir",
    ":-backend:dir",
    "[-x]:y",
)
BAD_CHARACTER_REMOTES = (
    "host;id:/x",
    "ho\nst:/x",
    "ho$(id):/x",
    ":/x",
    "@host:/x",
    " vault:bucket",
    "vault :bucket",
    "user@ho st:/x",
    "sftp:ho st:/repo",
    "ssh://ho st/r",
    ":a backend:dir",
    "off\tsite:x",
)


@pytest.mark.parametrize("path", LOCAL_PATHS)
def test_is_local_reads_a_slash_before_the_first_colon_as_local(path: str) -> None:
    assert portable.is_local(path)


@pytest.mark.parametrize("path", REMOTE_PATHS)
def test_is_local_reads_a_colon_with_no_slash_before_it_as_remote(path: str) -> None:
    assert not portable.is_local(path)


@pytest.mark.parametrize("spec", [*LOCAL_PATHS, *ACCEPTED_REMOTES])
def test_remote_refusal_accepts_local_paths_and_plain_hosts(spec: str) -> None:
    assert portable.remote_refusal(spec) is None


@pytest.mark.parametrize("spec", DASHED_REMOTES)
def test_remote_refusal_refuses_a_host_user_or_remote_beginning_with_a_dash(spec: str) -> None:
    refusal = portable.remote_refusal(spec)
    assert refusal is not None
    assert spec in refusal
    assert 'begins with "-"' in refusal


@pytest.mark.parametrize("spec", BAD_CHARACTER_REMOTES)
def test_remote_refusal_refuses_a_host_holding_a_character_parse_host_port_refuses(
    spec: str,
) -> None:
    assert portable.remote_refusal(spec) is not None


@pytest.mark.requires("bash")
def test_remote_refusal_gives_the_message_lib_bash_gives() -> None:
    """The Python and bash readers refuse the same specs with the same words."""
    specs = [*LOCAL_PATHS, *ACCEPTED_REMOTES, *DASHED_REMOTES, *BAD_CHARACTER_REMOTES]
    script = (
        '. "$1/lib/bash/targets.sh"; shift; for spec in "$@"; do '
        'remote_refusal "$spec" || true; printf "\\0"; done'
    )
    done = subprocess.run(  # noqa: S603 - fixed argv, the specs as arguments
        ["bash", "-c", script, "_", str(REPO_ROOT), *specs],  # noqa: S607 - bash on PATH
        capture_output=True,
        text=True,
        check=True,
    )
    from_bash = done.stdout.split("\0")[:-1]
    assert from_bash == [portable.remote_refusal(spec) or "" for spec in specs]


def test_either_is_remote_returns_true_when_either_side_remote() -> None:
    assert portable.either_is_remote("host:/x", "/y")
    assert portable.either_is_remote("/x", "host:/y")
    assert not portable.either_is_remote("/x", "/y")


def test_script_dir_finds_repo_root(tmp_path: Path) -> None:
    (tmp_path / "lib" / "bash").mkdir(parents=True)
    (tmp_path / "src" / "utilifex").mkdir(parents=True)
    nested = tmp_path / "scripts" / "deep"
    nested.mkdir(parents=True)
    assert portable.script_dir(nested) == tmp_path


def test_script_dir_raises_when_no_repo_above(tmp_path: Path) -> None:
    with pytest.raises(FileNotFoundError):
        portable.script_dir(tmp_path)
