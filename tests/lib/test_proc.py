"""Tests for `utilifex.proc`."""

from __future__ import annotations

import os
from pathlib import Path

import pytest

from utilifex import proc


def test_is_dry_run_reads_env(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("DRY_RUN", raising=False)
    assert not proc.is_dry_run()
    monkeypatch.setenv("DRY_RUN", "1")
    assert proc.is_dry_run()


def test_run_executes_when_not_dry_run(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.delenv("DRY_RUN", raising=False)
    target = tmp_path / "marker"
    proc.run(["touch", str(target)])
    assert target.is_file()


def test_run_skips_when_dry_run(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setenv("DRY_RUN", "1")
    target = tmp_path / "no-marker"
    result = proc.run(["touch", str(target)])
    assert result.returncode == 0
    assert not target.exists()


def test_run_raises_process_error_on_failure(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.delenv("DRY_RUN", raising=False)
    with pytest.raises(proc.ProcessError) as excinfo:
        proc.run(["false"])
    assert excinfo.value.returncode != 0


def test_run_check_false_returns_nonzero_without_raising(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.delenv("DRY_RUN", raising=False)
    result = proc.run(["false"], check=False)
    assert result.returncode != 0


def test_run_rejects_empty_argv() -> None:
    with pytest.raises(ValueError, match="non-empty argv"):
        proc.run([])


def test_run_raises_for_missing_command(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("DRY_RUN", raising=False)
    with pytest.raises(proc.ProcessError) as excinfo:
        proc.run(["definitely_not_a_real_command_xyz123"])
    assert excinfo.value.returncode == 127


def test_proc_keeps_no_alias_of_portable_have() -> None:
    """`utilifex.portable.have` is the one command check; `proc.have_command` was a copy."""
    assert not hasattr(proc, "have_command")


def test_run_capture_returns_stdout(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("DRY_RUN", raising=False)
    result = proc.run(["echo", "hello"], capture=True)
    assert "hello" in result.stdout


def test_run_with_cwd(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("DRY_RUN", raising=False)
    result = proc.run(["pwd"], cwd=tmp_path, capture=True)
    assert str(tmp_path) in result.stdout


def test_run_with_env(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("DRY_RUN", raising=False)
    result = proc.run(
        ["sh", "-c", "echo $MY_VAR"],
        env={**os.environ, "MY_VAR": "test_value_42"},
        capture=True,
    )
    assert "test_value_42" in result.stdout


def test_process_error_message_contains_command_and_code() -> None:
    err = proc.ProcessError(["false"], returncode=1, stderr="oops")
    msg = str(err)
    assert "false" in msg
    assert "1" in msg


@pytest.mark.parametrize("value", ["true", "yes", "2"])
def test_is_dry_run_refuses_a_value_that_is_not_0_or_1(
    monkeypatch: pytest.MonkeyPatch, value: str
) -> None:
    monkeypatch.setenv("DRY_RUN", value)
    with pytest.raises(ValueError, match="DRY_RUN"):
        proc.is_dry_run()
