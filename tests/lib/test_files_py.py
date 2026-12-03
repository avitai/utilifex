"""Tests for `utilifex.files`."""

from __future__ import annotations

import os
import stat
from collections.abc import Iterator
from pathlib import Path

import pytest

from utilifex.files import OutputRefusedError, check_destination, replace_on_success


@pytest.fixture
def umask_022() -> Iterator[None]:
    """Run the test under umask 022, restoring the caller's afterwards."""
    previous = os.umask(0o022)
    try:
        yield
    finally:
        os.umask(previous)


def _mode(path: Path) -> int:
    return stat.S_IMODE(path.stat().st_mode)


def test_the_output_appears_whole_when_the_block_succeeds(tmp_path: Path) -> None:
    target = tmp_path / "out.txt"
    target.write_text("old\n", encoding="utf-8")
    with replace_on_success(target) as handle:
        handle.write("new\n")
        assert target.read_text(encoding="utf-8") == "old\n"
    assert target.read_text(encoding="utf-8") == "new\n"
    assert sorted(p.name for p in tmp_path.iterdir()) == ["out.txt"]


def test_a_failing_block_leaves_the_old_output_and_no_temporary_file(tmp_path: Path) -> None:
    target = tmp_path / "out.txt"
    target.write_text("old\n", encoding="utf-8")

    def write_half() -> None:
        with replace_on_success(target) as handle:
            handle.write("partial")
            raise RuntimeError("half way")

    with pytest.raises(RuntimeError, match="half way"):
        write_half()
    assert target.read_text(encoding="utf-8") == "old\n"
    assert sorted(p.name for p in tmp_path.iterdir()) == ["out.txt"]


@pytest.mark.usefixtures("umask_022")
def test_the_output_gets_the_mode_a_plain_open_gives(tmp_path: Path) -> None:
    target = tmp_path / "out.txt"
    plain = tmp_path / "plain.txt"
    plain.write_text("", encoding="utf-8")
    with replace_on_success(target) as handle:
        handle.write("x")
    assert _mode(target) == _mode(plain) == 0o644


def test_newline_is_passed_to_the_file(tmp_path: Path) -> None:
    target = tmp_path / "out.csv"
    with replace_on_success(target, newline="") as handle:
        handle.write("a\r\nb\r\n")
    assert target.read_bytes() == b"a\r\nb\r\n"


# In the C locale Python decodes standard input with errors="surrogateescape", so bytes that are
# not UTF-8 arrive as lone surrogates and no error is raised: a script that reads sys.stdin as it
# comes behaves differently from one locale to the next.
_READS_STDIN = (
    "import sys\n"
    "from utilifex.files import utf8_stream\n"
    "try:\n"
    "    text = utf8_stream(sys.stdin).read()\n"
    "except UnicodeDecodeError:\n"
    "    sys.exit(2)\n"
    "utf8_stream(sys.stdout).write(text)\n"
)


def _run_reader(data: bytes, locale: str, program: str = _READS_STDIN) -> tuple[int, bytes]:
    import subprocess  # noqa: PLC0415 - used by these two tests only
    import sys  # noqa: PLC0415

    env = {**os.environ, "LC_ALL": locale, "LANG": locale}
    env.pop("PYTHONUTF8", None)
    env.pop("PYTHONIOENCODING", None)
    done = subprocess.run(  # noqa: S603 - fixed argv
        [sys.executable, "-c", program], input=data, capture_output=True, check=False, env=env
    )
    return done.returncode, done.stdout


@pytest.mark.parametrize("locale", ["C", "C.UTF-8", "POSIX"])
def test_utf8_stream_refuses_bytes_that_are_not_utf8_in_any_locale(locale: str) -> None:
    status, _ = _run_reader(b'{"a": "caf\xe9"}', locale)
    assert status == 2


@pytest.mark.parametrize("locale", ["C", "C.UTF-8", "POSIX"])
def test_utf8_stream_carries_utf8_through_in_any_locale(locale: str) -> None:
    status, out = _run_reader("café\n".encode(), locale)
    assert status == 0
    assert out == "café\n".encode()


def test_utf8_stream_can_carry_other_bytes_through_when_asked() -> None:
    program = _READS_STDIN.replace(
        "utf8_stream(sys.stdin)", 'utf8_stream(sys.stdin, errors="surrogateescape")'
    ).replace("utf8_stream(sys.stdout)", 'utf8_stream(sys.stdout, errors="surrogateescape")')
    status, out = _run_reader(b"caf\xe9\n", "C", program)
    assert status == 0
    assert out == b"caf\xe9\n"


@pytest.mark.usefixtures("umask_022")
def test_a_replaced_output_keeps_its_mode(tmp_path: Path) -> None:
    # os.replace renames the new file over the old one, so the old inode's mode is lost unless
    # it is copied: an existing 0600 output would come back 0644.
    target = tmp_path / "out.txt"
    target.write_text("old\n", encoding="utf-8")
    target.chmod(0o600)
    with replace_on_success(target) as handle:
        handle.write("new\n")
    assert _mode(target) == 0o600
    target.chmod(0o640)
    with replace_on_success(target) as handle:
        handle.write("newer\n")
    assert _mode(target) == 0o640


@pytest.mark.usefixtures("umask_022")
def test_mode_makes_the_output_private_from_the_first_byte(tmp_path: Path) -> None:
    target = tmp_path / "wg0.conf"
    with replace_on_success(target, mode=0o600) as handle:
        handle.write("PrivateKey = x\n")
        handle.flush()
        written = [p for p in tmp_path.iterdir() if p.name != "wg0.conf"]
        assert [_mode(p) for p in written] == [0o600]
    assert _mode(target) == 0o600
    target.chmod(0o644)
    with replace_on_success(target, mode=0o600) as handle:
        handle.write("PrivateKey = y\n")
    assert _mode(target) == 0o600


def test_a_destination_that_is_a_directory_is_refused(tmp_path: Path) -> None:
    target = tmp_path / "out.d"
    target.mkdir()
    with pytest.raises(OutputRefusedError, match="is a directory"):  # noqa: SIM117
        with replace_on_success(target) as handle:
            handle.write("x")
    assert list(target.iterdir()) == []
    assert sorted(p.name for p in tmp_path.iterdir()) == ["out.d"]


@pytest.mark.parametrize("kind", ["file", "directory"])
def test_a_destination_that_is_a_symbolic_link_is_refused(tmp_path: Path, kind: str) -> None:
    real = tmp_path / "real"
    if kind == "file":
        real.write_text("target\n", encoding="utf-8")
    else:
        real.mkdir()
    link = tmp_path / "link"
    link.symlink_to(real)
    with pytest.raises(OutputRefusedError, match="symbolic link"):  # noqa: SIM117
        with replace_on_success(link) as handle:
            handle.write("x")
    assert link.is_symlink()
    if kind == "file":
        assert real.read_text(encoding="utf-8") == "target\n"
    assert sorted(p.name for p in tmp_path.iterdir()) == ["link", "real"]


def test_a_destination_whose_directory_does_not_exist_is_refused(tmp_path: Path) -> None:
    target = tmp_path / "absent" / "out.txt"
    with pytest.raises(OutputRefusedError, match="does not exist"):  # noqa: SIM117
        with replace_on_success(target) as handle:
            handle.write("x")
    assert not (tmp_path / "absent").exists()


def test_a_refusal_is_an_oserror_naming_the_destination(tmp_path: Path) -> None:
    target = tmp_path / "out.d"
    target.mkdir()
    with pytest.raises(OSError, match=str(target)):  # noqa: SIM117
        with replace_on_success(target):
            pass


_WRITES_THEN_SIGNAL = (
    "import os, signal, sys\n"
    "from pathlib import Path\n"
    "from utilifex.files import replace_on_success\n"
    "with replace_on_success(Path(sys.argv[1])) as handle:\n"
    "    handle.write('partial')\n"
    "    handle.flush()\n"
    "    os.kill(os.getpid(), getattr(signal, sys.argv[2]))\n"
)


@pytest.mark.parametrize("signal_name", ["SIGINT", "SIGTERM"])
def test_a_signal_inside_the_block_leaves_no_temporary_file(
    tmp_path: Path, signal_name: str
) -> None:
    import subprocess  # noqa: PLC0415 - used by this test only
    import sys  # noqa: PLC0415

    target = tmp_path / "out.txt"
    target.write_text("old\n", encoding="utf-8")
    # The child runs unmeasured. With `sigterm = true` coverage gives a measured process a
    # SIGTERM handler of its own, and replace_on_success leaves a program's own handler alone, so
    # under coverage this test would be of coverage's handler, not of the default one.
    env = {k: v for k, v in os.environ.items() if not k.startswith("COVERAGE_")}
    done = subprocess.run(  # noqa: S603 - fixed argv
        [sys.executable, "-c", _WRITES_THEN_SIGNAL, str(target), signal_name],
        capture_output=True,
        check=False,
        env=env,
    )
    assert done.returncode != 0
    assert target.read_text(encoding="utf-8") == "old\n"
    assert sorted(p.name for p in tmp_path.iterdir()) == ["out.txt"]


# A destination that exists and is not a regular file is refused, as lib/bash/files.sh refuses
# it: renaming over a FIFO or a device node replaces the node, and writing into one is not
# writing a file (GNU install and sed -i likewise work only on regular files).


def test_a_fifo_is_refused_and_left_in_place(tmp_path: Path) -> None:
    fifo = tmp_path / "pipe"
    os.mkfifo(fifo)
    with pytest.raises(OutputRefusedError, match="not a regular file"), replace_on_success(fifo):
        pass
    assert stat.S_ISFIFO(fifo.lstat().st_mode)
    assert sorted(p.name for p in tmp_path.iterdir()) == ["pipe"]


def test_a_device_node_is_refused() -> None:
    with pytest.raises(OutputRefusedError, match="not a regular file"):
        check_destination(Path("/dev/null"))


def test_a_destination_that_became_a_fifo_is_refused_at_the_rename(tmp_path: Path) -> None:
    target = tmp_path / "out.txt"

    def write_while_a_fifo_appears() -> None:
        with replace_on_success(target) as handle:
            handle.write("new")
            os.mkfifo(target)

    with pytest.raises(OutputRefusedError):
        write_while_a_fifo_appears()
    assert stat.S_ISFIFO(target.lstat().st_mode)


def test_a_hard_linked_destination_is_replaced_and_the_other_link_keeps_the_old_text(
    tmp_path: Path,
) -> None:
    # What a rename-based writer does (GNU sed -i, rsync without --inplace): documented.
    target = tmp_path / "out.txt"
    target.write_text("old", encoding="utf-8")
    other = tmp_path / "other.txt"
    other.hardlink_to(target)
    with replace_on_success(target) as handle:
        handle.write("new")
    assert target.read_text(encoding="utf-8") == "new"
    assert other.read_text(encoding="utf-8") == "old"


def test_check_destination_accepts_a_new_or_regular_file_and_creates_nothing(
    tmp_path: Path,
) -> None:
    check_destination(tmp_path / "new.txt")
    (tmp_path / "file.txt").write_text("x", encoding="utf-8")
    check_destination(tmp_path / "file.txt")
    assert sorted(p.name for p in tmp_path.iterdir()) == ["file.txt"]


@pytest.mark.parametrize("kind", ["dir", "link", "fifo", "missing-parent"])
def test_check_destination_refuses_what_replace_on_success_refuses(
    tmp_path: Path, kind: str
) -> None:
    target = tmp_path / kind
    if kind == "dir":
        target.mkdir()
    elif kind == "link":
        target.symlink_to(tmp_path / "elsewhere")
    elif kind == "fifo":
        os.mkfifo(target)
    else:
        target = tmp_path / "absent" / "out.txt"
    with pytest.raises(OutputRefusedError, match=str(target)):
        check_destination(target)
