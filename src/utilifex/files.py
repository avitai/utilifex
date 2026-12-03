"""Write an output only when it is complete.

Mirrors `output_begin` and `output_commit` in `lib/bash/files.sh`: the same refusals, the same
modes.
"""

from __future__ import annotations

import contextlib
import io
import os
import signal
import stat
import tempfile
import threading
from collections.abc import Generator
from pathlib import Path
from types import FrameType
from typing import IO, Literal, NoReturn, TextIO, cast

#: The exit status of a run ended by INT or TERM, as `lib/bash/traps.sh` gives it.
INTERRUPTED_STATUS = 130


class OutputRefusedError(OSError):
    """A destination `replace_on_success` will not write, with the reason as its message.

    A directory, a symbolic link (to anything: it is neither written through nor replaced) and
    a path whose directory does not exist. An `OSError`, so a caller that reports a failed
    write reports this too.
    """


def _umask() -> int:
    """Return the process umask, which can only be read by setting it."""
    mask = os.umask(0)
    os.umask(mask)
    return mask


def _refusal(path: Path) -> str | None:
    """Why `path` may not be written, or `None` when it may.

    A symbolic link is refused whatever it points to: tools disagree on it (`cp` writes through
    a link, `sed -i` and rsync replace the link itself), and an output that may hold a secret
    must not land wherever a link someone else placed points. Any other file that is not a
    regular one (a FIFO, a socket, a device node such as /dev/null) is refused as well:
    renaming over it replaces the node, and writing into it is not writing a file.
    """
    try:
        mode = path.lstat().st_mode
    except (FileNotFoundError, NotADirectoryError):
        mode = None
    except OSError as e:
        return f"refusing to write {path}: {e.strerror or e}"
    reason: str | None = None
    if mode is not None and stat.S_ISLNK(mode):
        reason = "it is a symbolic link"
    elif mode is not None and stat.S_ISDIR(mode):
        reason = "it is a directory"
    elif mode is not None and not stat.S_ISREG(mode):
        reason = "it is not a regular file"
    elif input_problem(path.parent, want="directory") is not None:
        reason = f"its directory {path.parent} does not exist"
    elif not os.access(path.parent, os.W_OK):
        reason = f"its directory {path.parent} cannot be written"
    return None if reason is None else f"refusing to write {path}: {reason}"


def input_problem(path: Path, *, want: Literal["file", "directory"] = "file") -> str | None:
    """Why `path` is not a readable regular file (or directory), or `None` when it is one.

    `Path.is_file()` and its siblings answer `False` for a missing path but raise for any other
    error the underlying stat(2) meets: ENAMETOOLONG for a name longer than the system allows,
    EACCES for a parent directory that cannot be searched, ELOOP. A script that tested them
    alone ended such a run in a traceback. The reason comes back as words for the caller's
    message: "not found", "not a regular file", "not a directory", or the system's own text
    ("File name too long").
    """
    try:
        mode = path.stat().st_mode
    except (FileNotFoundError, NotADirectoryError):
        return "not found"
    except OSError as e:
        return e.strerror or str(e)
    if want == "file" and not stat.S_ISREG(mode):
        return "not a regular file"
    if want == "directory" and not stat.S_ISDIR(mode):
        return "not a directory"
    return None


def check_destination(path: Path) -> None:
    """Refuse now a destination `replace_on_success` would refuse when the run ends.

    As `output_check` in lib/bash/files.sh: call it before any work for a path the run writes
    only at its end, so a run never does its work and then fails to deliver it. Creates
    nothing.

    Raises:
        OutputRefusedError: `path` is a directory, a symbolic link or another file that is not
            a regular one, or its directory is missing or cannot be written.
    """
    refused = _refusal(path)
    if refused is not None:
        raise OutputRefusedError(refused)


def _final_mode(path: Path, mode: int | None) -> int:
    """The output's mode: `mode`; else that of the file it replaces; else a new file's."""
    if mode is not None:
        return mode
    try:
        return stat.S_IMODE(path.stat().st_mode)
    except FileNotFoundError:
        return 0o666 & ~_umask()


def _terminated(signum: int, frame: FrameType | None) -> NoReturn:
    """SIGTERM handler: raise, so the `with` blocks being left run their cleanup."""
    del signum, frame
    raise SystemExit(INTERRUPTED_STATUS)


@contextlib.contextmanager
def _sigterm_raises() -> Generator[None]:
    """For the block, make SIGTERM raise `SystemExit(130)`, as SIGINT raises KeyboardInterrupt.

    Python's default for SIGTERM ends the process at once, without unwinding, so a temporary
    file would stay behind. Left alone outside the main thread, where no handler can be set,
    and where the program has a SIGTERM handler of its own.
    """
    if (
        threading.current_thread() is not threading.main_thread()
        or signal.getsignal(signal.SIGTERM) is not signal.SIG_DFL
    ):
        yield
        return
    signal.signal(signal.SIGTERM, _terminated)
    try:
        yield
    finally:
        signal.signal(signal.SIGTERM, signal.SIG_DFL)


@contextlib.contextmanager
def replace_on_success(
    path: Path, *, newline: str | None = None, mode: int | None = None
) -> Generator[IO[str]]:
    """Yield a text file beside `path` that replaces `path` only if the block succeeds.

    The file is created in `path`'s directory, so the final rename never crosses a file
    system, with mode 0600 while it is written (as `tempfile` creates it). It then gets `mode`
    when given; else, replacing a file, that file's mode (`os.replace` renames the new file
    over the old one, so the old mode is copied explicitly, as an editor that saves by renaming
    does); else the mode a plain `open(path, "w")` gives a new file, 0666 less the umask. When
    the block raises, or the process gets SIGINT or SIGTERM in it, the temporary file is
    removed and `path` is left as it was. Over a regular file with other hard links the rename
    replaces this name only, and the other names keep the old text, as with every
    rename-based writer (GNU sed -i, rsync without --inplace). A script that writes to a
    stream (`-`) where its help says so writes there directly and never calls this.

    Args:
        path: The output to write.
        newline: Passed to the file, as `open()` takes it (`""` for the `csv` module).
        mode: The output's mode whether it is new or replaced, for a file that must be private
            (0o600) from its first byte.

    Yields:
        The open temporary file, UTF-8 encoded.

    Raises:
        OutputRefusedError: `check_destination` refuses `path`, before the block or when it
            ends; nothing is written.
        OSError: The temporary file could not be created, written or renamed.
    """
    check_destination(path)
    with (
        _sigterm_raises(),
        tempfile.NamedTemporaryFile(
            "w",
            encoding="utf-8",
            newline=newline,
            dir=path.parent,
            prefix=f".{path.name}.",
            delete=False,
        ) as handle,
    ):
        tmp = Path(handle.name)
        try:
            yield handle
        except BaseException:
            handle.close()
            tmp.unlink(missing_ok=True)
            raise
    try:
        check_destination(path)
        tmp.chmod(_final_mode(path, mode))
        tmp.replace(path)
    # Any end here, an interruption included, leaves no temporary file behind.
    except BaseException:
        tmp.unlink(missing_ok=True)
        raise


def utf8_stream(stream: TextIO, *, errors: str = "strict", newline: str | None = None) -> TextIO:
    """Make a standard stream read or write UTF-8 whatever the locale, and return it.

    Python picks a standard stream's encoding and error handling from the locale: in the C and
    POSIX locales bytes that are not UTF-8 are read as lone surrogates without an error
    (`surrogateescape`), where a UTF-8 locale raises. A script that reads `sys.stdin` as it comes
    therefore accepts on one machine what it refuses on another.

    Args:
        stream: `sys.stdin`, `sys.stdout` or `sys.stderr`.
        errors: `"strict"` to refuse bytes that are not UTF-8; `"surrogateescape"` to carry them
            through unchanged, for a filter that must not alter lines it does not parse.
        newline: Passed to the stream when given, as `open()` takes it (`""` for `csv`).

    Returns:
        The same stream, reconfigured.

    Raises:
        TypeError: The stream cannot be reconfigured (it is not an `io.TextIOWrapper`).
    """
    if not isinstance(stream, io.TextIOWrapper):
        msg = f"cannot set the encoding of {type(stream).__name__}"
        raise TypeError(msg)
    if newline is None:
        stream.reconfigure(encoding="utf-8", errors=errors)
    else:
        stream.reconfigure(encoding="utf-8", errors=errors, newline=newline)
    return cast("TextIO", stream)
