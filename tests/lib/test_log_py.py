"""Tests for `utilifex.log`."""

from __future__ import annotations

import logging
from pathlib import Path

import pytest

from utilifex import log


def test_get_logger_returns_named_logger() -> None:
    lg = log.get_logger("utilifex.test.subsystem")
    assert isinstance(lg, logging.Logger)
    assert lg.name == "utilifex.test.subsystem"


def test_configure_creates_log_file(tmp_path: Path) -> None:
    log_path = log.configure(name="demo", level="DEBUG", log_dir=tmp_path)
    assert log_path is not None
    assert log_path.is_file()
    assert log_path.parent == tmp_path
    # Log a message and confirm it lands in the file.
    log.get_logger("demo").info("hello-marker")
    for handler in logging.getLogger().handlers:
        handler.flush()
    contents = log_path.read_text(encoding="utf-8")
    assert "hello-marker" in contents


def test_configure_logs_under_xdg_state_home_by_default(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    # As log_init in lib/bash/log.sh: $LOG_DIR, else $XDG_STATE_HOME/utilifex/logs.
    monkeypatch.delenv("LOG_DIR", raising=False)
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
    log_path = log.configure(name="demo")
    assert log_path is not None
    assert log_path.parent == tmp_path / "state" / "utilifex" / "logs"
    assert log_path.is_file()


@pytest.mark.parametrize("xdg", [None, "", "relative/state"])
def test_configure_falls_back_to_home_when_xdg_state_home_is_not_usable(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, xdg: str | None
) -> None:
    monkeypatch.delenv("LOG_DIR", raising=False)
    if xdg is None:
        monkeypatch.delenv("XDG_STATE_HOME", raising=False)
    else:
        monkeypatch.setenv("XDG_STATE_HOME", xdg)
    monkeypatch.setenv("HOME", str(tmp_path / "home"))
    log_path = log.configure(name="demo")
    assert log_path is not None
    assert log_path.parent == tmp_path / "home" / ".local" / "state" / "utilifex" / "logs"


def test_configure_honours_log_dir(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("LOG_DIR", str(tmp_path / "chosen"))
    log_path = log.configure(name="demo")
    assert log_path is not None
    assert log_path.parent == tmp_path / "chosen"


def test_a_relative_log_dir_is_ignored_with_one_warning(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, caplog: pytest.LogCaptureFixture
) -> None:
    # As log_init in lib/bash/log.sh, by the XDG Base Directory Specification's rule that a
    # relative path is invalid: the log would otherwise land in whatever directory the run
    # started in.
    monkeypatch.chdir(tmp_path)
    monkeypatch.setenv("LOG_DIR", "rel")
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
    with caplog.at_level(logging.WARNING):
        log_path = log.configure(name="demo")
    assert log_path is not None
    assert log_path.parent == tmp_path / "state" / "utilifex" / "logs"
    assert not (tmp_path / "rel").exists()
    warnings = [r.getMessage() for r in caplog.records if "LOG_DIR" in r.getMessage()]
    assert len(warnings) == 1


def test_a_log_directory_that_cannot_be_made_leaves_console_logging(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch, caplog: pytest.LogCaptureFixture
) -> None:
    # A file where the directory should be: refused for root as for anyone.
    (tmp_path / "taken").write_text("", encoding="utf-8")
    monkeypatch.setenv("LOG_DIR", str(tmp_path / "taken" / "logs"))
    with caplog.at_level(logging.WARNING):
        log_path = log.configure(name="demo")
    assert log_path is None
    messages = [record.getMessage() for record in caplog.records]
    warnings = [m for m in messages if "cannot write a log file" in m]
    assert len(warnings) == 1
    assert str(tmp_path / "taken" / "logs") in warnings[0]


def test_configure_can_skip_file_handler() -> None:
    log_path = log.configure(name="demo", add_file_handler=False)
    assert log_path is None


def test_configure_resolves_log_level_from_env(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setenv("UTILIFEX_LOG_LEVEL", "WARN")
    log.configure(name="demo", add_file_handler=False)
    assert logging.getLogger().level == logging.WARNING


def test_a_test_leaves_no_handler_of_its_own_on_the_root_logger() -> None:
    """Runs after the tests above, each of which called `configure`."""
    left = [
        handler
        for handler in logging.getLogger().handlers
        if not type(handler).__module__.startswith("_pytest")
    ]
    assert left == []
