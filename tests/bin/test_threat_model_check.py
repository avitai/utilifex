"""Tests for ``bin/threat-model-check``.

The linter walks ``scripts/`` and asserts script-level invariants from
the threat model: standardized header, bash universal-flag wiring,
Python ``utilifex.cli`` import.
"""

from __future__ import annotations

import importlib.util
import sys
from importlib.machinery import SourceFileLoader
from pathlib import Path
from types import ModuleType
from typing import Any, cast

import pytest

REPO_ROOT = Path(__file__).resolve().parents[2]
LINTER = REPO_ROOT / "bin" / "threat-model-check"


@pytest.fixture(scope="module")
def linter() -> ModuleType:
    """Load ``bin/threat-model-check`` as a module.

    Registers the module in ``sys.modules`` before executing it so the
    ``@dataclass`` decorator can resolve forward references via
    ``sys.modules[cls.__module__]``.
    """
    loader = SourceFileLoader("threat_model_check", str(LINTER))
    spec = importlib.util.spec_from_loader("threat_model_check", loader)
    assert spec is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules["threat_model_check"] = module
    # Run as a program, the tool finds bin/_clone_interpreter.py beside it because Python puts the
    # program's directory first on sys.path; loaded as a module here, it is put there by hand.
    sys.path.insert(0, str(LINTER.parent))
    try:
        loader.exec_module(module)
    finally:
        sys.path.remove(str(LINTER.parent))
    return module


def _check_one(linter: ModuleType, script: Path) -> tuple[int, list[Any]]:
    """Run check_one against ``script`` and return (checked, findings)."""
    cls: Any = linter.Report
    report = cls()
    fn: Any = linter.check_one
    fn(script, report)
    return report.checked, list(report.findings)


@pytest.fixture
def good_bash_script(tmp_path: Path) -> Path:
    """A bash script that satisfies every invariant."""
    script = tmp_path / "good.sh"
    script.write_text(
        "#!/usr/bin/env bash\n"
        "#\n"
        "# Purpose: do a thing\n"
        "# Tags: t1, t2\n"
        "# Category: example\n"
        "# OS: both\n"
        "# Status: released\n"
        "#\n"
        "set -Eeuo pipefail\n"
        ". lib/bash/log.sh\n"
        'args_parse_common "$@"\n'
        "log_init demo\n"
        "trap_init\n"
        "echo hi\n",
        encoding="utf-8",
    )
    return script


@pytest.fixture
def good_python_script(tmp_path: Path) -> Path:
    """A Python script that satisfies every invariant."""
    script = tmp_path / "good.py"
    script.write_text(
        "#!/usr/bin/env python3\n"
        'r"""Purpose: do a thing.\n'
        "\n"
        "Tags: t1, t2\n"
        "Category: example\n"
        "OS: both\n"
        "Status: held\n"
        "Held-Reason: new: not yet reviewed\n"
        '"""\n'
        "from utilifex.cli import build_app, prepare_context, finalize_report\n"
        "def main():\n"
        "    pass\n",
        encoding="utf-8",
    )
    return script


def test_good_bash_script_has_no_findings(linter: ModuleType, good_bash_script: Path) -> None:
    """A correctly-shaped bash script must produce zero findings."""
    checked, findings = _check_one(linter, good_bash_script)
    assert checked == 1
    assert findings == []


def test_good_python_script_has_no_findings(linter: ModuleType, good_python_script: Path) -> None:
    """A correctly-shaped Python script must produce zero findings."""
    checked, findings = _check_one(linter, good_python_script)
    assert checked == 1
    assert findings == []


def test_missing_set_eopipefail_is_flagged(linter: ModuleType, tmp_path: Path) -> None:
    """A bash script without ``set -Eeuo pipefail`` must be flagged."""
    script = tmp_path / "bad.sh"
    script.write_text(
        "#!/usr/bin/env bash\n"
        "# Purpose: thing\n"
        "# Tags: a\n"
        "# Category: c\n"
        "# OS: both\n"
        ". lib/bash/log.sh\n"
        'args_parse_common "$@"\n'
        "log_init x\n"
        "trap_init\n",
        encoding="utf-8",
    )
    _, findings = _check_one(linter, script)
    rules = {(f.rule, "pipefail" in f.message) for f in findings}
    assert ("BASH-INVARIANT", True) in rules


def test_missing_header_field_is_flagged(linter: ModuleType, tmp_path: Path) -> None:
    """Missing required header fields must be reported."""
    script = tmp_path / "bad.sh"
    script.write_text(
        "#!/usr/bin/env bash\n"
        "# Purpose: thing\n"
        "# Category: example\n"
        "# (no Tags, no OS)\n"
        "set -Eeuo pipefail\n"
        ". lib/bash/log.sh\n"
        'args_parse_common "$@"\n'
        "log_init x\n"
        "trap_init\n",
        encoding="utf-8",
    )
    _, findings = _check_one(linter, script)
    missing = {f.message for f in findings if f.rule == "HEADER-MISSING-FIELD"}
    # Tags and OS were omitted. Category is present and is no header field: it is the directory.
    assert any("Tags" in m for m in missing)
    assert any("OS" in m for m in missing)
    assert not any("Category" in m for m in missing)


@pytest.mark.parametrize(
    ("status_lines", "message"),
    [
        ("", "missing header field: Status"),
        ("# Status: draft\n", 'Status is "draft"; it must be released or held'),
        ("# Status: held\n", "Status: held needs a Held-Reason: line saying why"),
    ],
)
def test_a_missing_unknown_or_unexplained_status_is_flagged(
    linter: ModuleType, good_bash_script: Path, status_lines: str, message: str
) -> None:
    text = good_bash_script.read_text(encoding="utf-8").replace("# Status: released\n", "")
    good_bash_script.write_text(text.replace("# OS: both\n", "# OS: both\n" + status_lines))
    _, findings = _check_one(linter, good_bash_script)
    assert [(f.rule, f.message) for f in findings] == [("HEADER-STATUS", message)]


def test_python_without_utilifex_cli_import_is_flagged(linter: ModuleType, tmp_path: Path) -> None:
    """A Python script that doesn't import from ``utilifex.cli`` must fail."""
    script = tmp_path / "bad.py"
    script.write_text(
        "#!/usr/bin/env python3\n"
        '"""Purpose: thing.\n'
        "\n"
        "Tags: a\n"
        "Category: c\n"
        "OS: both\n"
        '"""\n'
        "def main():\n"
        "    prepare_context()\n"
        "    finalize_report()\n",
        encoding="utf-8",
    )
    _, findings = _check_one(linter, script)
    assert any(f.rule == "PYTHON-INVARIANT" and "utilifex.cli" in f.message for f in findings)


def test_bash_wrong_shebang_is_flagged(linter: ModuleType, tmp_path: Path) -> None:
    """A bash script that doesn't start with the expected shebang fails."""
    script = tmp_path / "bad.sh"
    script.write_text(
        "#!/bin/sh\n"
        "# Purpose: thing\n"
        "# Tags: a\n"
        "# Category: c\n"
        "# OS: both\n"
        "set -Eeuo pipefail\n"
        ". lib/bash/log.sh\n"
        'args_parse_common "$@"\n'
        "log_init x\n"
        "trap_init\n",
        encoding="utf-8",
    )
    _, findings = _check_one(linter, script)
    assert any(f.rule == "BASH-SHEBANG" for f in findings)


def test_unreadable_path_yields_unreadable_finding(linter: ModuleType, tmp_path: Path) -> None:
    """Calling check_one on a non-existent path produces an UNREADABLE finding."""
    missing = tmp_path / "does-not-exist.sh"
    _, findings = _check_one(linter, missing)
    assert any(f.rule == "UNREADABLE" for f in findings)


def test_allowlist_suppresses_matching_finding(
    linter: ModuleType, monkeypatch: pytest.MonkeyPatch, tmp_path: Path
) -> None:
    """A finding for a path matching the allowlist must be suppressed."""
    cls: Any = linter.Report
    fn: Any = linter.check_one

    # Build a script under REPO_ROOT/scripts/file-transfer/legacy.sh by faking
    # REPO_ROOT to tmp_path and creating that exact relative path.
    fake_root = tmp_path
    (fake_root / "scripts" / "file-transfer").mkdir(parents=True)
    legacy = fake_root / "scripts" / "file-transfer" / "legacy.sh"
    legacy.write_text(
        "#!/usr/bin/env bash\n"
        "# Purpose: legacy thing\n"
        "# Tags: a\n"
        "# Category: file-transfer\n"
        "# OS: both\n"
        "# Status: released\n"
        "set -Eeuo pipefail\n"
        ". lib/bash/log.sh\n"
        "log_init x\n"
        "trap_init\n",
        encoding="utf-8",
    )
    monkeypatch.setattr(linter, "REPO_ROOT", fake_root)
    monkeypatch.setattr(
        linter,
        "ALLOWLIST",
        (
            (
                "scripts/file-transfer/legacy.sh",
                "BASH-INVARIANT",
                "test allowlist entry",
            ),
        ),
    )
    report = cls()
    fn(legacy, report)
    # Allowlist absorbs the args_parse_common finding; report stays OK.
    assert report.ok
    assert len(report.allowlisted) >= 1


def test_real_repo_passes(linter: ModuleType) -> None:
    """The real scripts/ tree must be green (with the allowlist applied)."""
    cls: Any = linter.Report
    report = cls()
    fn: Any = linter.check_one
    iter_fn: Any = linter.iter_scripts
    scripts_root = cast("Path", linter.SCRIPTS_ROOT)
    for path in iter_fn([scripts_root]):
        fn(path, report)
    assert report.ok, render_failures(linter, report)


def render_failures(linter: ModuleType, report: Any) -> str:
    """Produce a useful failure message for test_real_repo_passes."""
    fn: Any = linter.render_report
    return cast("str", fn(report))
