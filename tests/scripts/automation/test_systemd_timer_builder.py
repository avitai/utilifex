"""Tests for `scripts/automation/systemd-timer-builder.py`.

The script is run as a user runs it. `systemd-analyze` and `systemctl` are stand-ins first on
PATH where a test needs them to answer a given way; the tests marked Linux only run the host's
own `systemd-analyze verify` over the units the script wrote.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
from pathlib import Path
from typing import cast

import pytest

from script_runner import run_script, stand_in, tree_snapshot

REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPT_PATH = REPO_ROOT / "scripts" / "automation" / "systemd-timer-builder.py"
BASE_SPEC = 'name = "demo"\nexec = "/bin/true"\non_calendar = "*-*-* 03:00:00"\n'

_FAKE = r"""
import os, sys
with open(os.environ["ARGV_LOG"], "a") as log:
    log.write(" ".join([os.path.basename(sys.argv[0])] + sys.argv[1:]) + "\n")
if os.path.basename(sys.argv[0]) == "systemd-analyze" and "every" in sys.argv[-1]:
    sys.stderr.write("Failed to parse calendar specification\n")
    sys.exit(1)
sys.exit(int(os.environ.get("FAKE_SYSTEMCTL_RC", "0")) if "systemctl" in sys.argv[0] else 0)
"""


def _run(
    tmp_path: Path, spec_text: str, *args: str, **fake: str
) -> tuple[int, dict[str, object], Path]:
    bin_dir = tmp_path / "bin"
    for name in ("systemd-analyze", "systemctl"):
        stand_in(bin_dir, name, _FAKE)
    spec = tmp_path / "t.toml"
    spec.write_text(spec_text, encoding="utf-8")
    out = tmp_path / "units"
    report = tmp_path / "r.json"
    env = {
        **os.environ,
        "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
        "ARGV_LOG": str(tmp_path / "argv.log"),
        **fake,
    }
    result = run_script(
        SCRIPT_PATH,
        *("--spec", str(spec), "--output", str(out), *args, "--json-report", str(report)),
        env=env,
    )
    payload: dict[str, object] = json.loads(report.read_text(encoding="utf-8"))
    return result.returncode, payload, out


def _verify(unit: Path) -> subprocess.CompletedProcess[str]:
    analyze = shutil.which("systemd-analyze")
    assert analyze is not None
    return subprocess.run(  # noqa: S603 - argv from shutil.which
        [analyze, "verify", str(unit)], check=False, capture_output=True, text=True
    )


def test_help_exits_zero() -> None:
    result = run_script(SCRIPT_PATH, "--help")
    assert result.returncode == 0
    assert "spec" in result.stdout.lower()


def test_missing_spec_errors(tmp_path: Path) -> None:
    result = run_script(SCRIPT_PATH, "--spec", str(tmp_path / "missing.toml"))
    assert result.returncode == 2


def test_writes_two_unit_files(tmp_path: Path) -> None:
    rc, payload, out = _run(tmp_path, BASE_SPEC)
    assert rc == 0
    assert (out / "demo.service").is_file()
    timer = (out / "demo.timer").read_text(encoding="utf-8")
    assert "OnCalendar=*-*-* 03:00:00" in timer
    assert "Persistent=true" in timer
    counts = payload["counts"]
    assert isinstance(counts, dict)
    assert counts["files_written"] == 2


def test_a_missing_or_bad_name_is_status_two(tmp_path: Path) -> None:
    rc, _, _ = _run(tmp_path, 'exec = "/bin/true"\non_calendar = "daily"\n')
    assert rc == 2
    rc, _, _ = _run(tmp_path, BASE_SPEC.replace('"demo"', '"has space"'))
    assert rc == 2


def test_environment_values_are_quoted_and_percent_doubled(tmp_path: Path) -> None:
    """systemd.exec: Environment= takes double-quoted assignments with C escapes; systemd.unit:
    "%%" is a single percent sign, and a lone % starts a specifier."""
    spec = BASE_SPEC + '[environment]\nA = "50% off"\nB = \'say "hi" \\ back\'\n'
    rc, _, out = _run(tmp_path, spec)
    assert rc == 0
    service = (out / "demo.service").read_text(encoding="utf-8")
    assert 'Environment="A=50%% off"' in service
    assert 'Environment="B=say \\"hi\\" \\\\ back"' in service


def test_a_percent_in_exec_and_description_reaches_the_command_literally(tmp_path: Path) -> None:
    spec = BASE_SPEC.replace('"/bin/true"', '"/bin/date +%F"') + 'description = "100% done"\n'
    rc, _, out = _run(tmp_path, spec)
    assert rc == 0
    service = (out / "demo.service").read_text(encoding="utf-8")
    assert "ExecStart=/bin/date +%%F" in service
    assert "Description=100%% done" in service


@pytest.mark.skipif(sys.platform != "linux", reason="Linux only")
def test_systemd_analyze_verify_accepts_the_units(tmp_path: Path) -> None:
    """Measured with systemd 255: the unescaped `+%F` is "Failed to resolve unit specifiers"."""
    spec = (
        BASE_SPEC.replace('"/bin/true"', '"/bin/date +%F"')
        + 'description = "100% done"\n[environment]\nA = "50% off"\nB = \'q"\\\'\n'
    )
    bin_dir = tmp_path / "bin"
    rc, _, out = _run(tmp_path, spec)
    assert rc == 0
    shutil.rmtree(bin_dir)
    result = _verify(out / "demo.service")
    assert result.returncode == 0, result.stderr


def test_persistent_must_be_a_boolean(tmp_path: Path) -> None:
    rc, _, out = _run(tmp_path, BASE_SPEC + 'persistent = "false"\n')
    assert rc == 2
    assert not (out / "demo.timer").exists()
    rc, _, out = _run(tmp_path, BASE_SPEC + "persistent = false\n")
    assert rc == 0
    assert "Persistent=false" in (out / "demo.timer").read_text(encoding="utf-8")


def test_an_on_calendar_systemd_rejects_is_status_two(tmp_path: Path) -> None:
    rc, payload, out = _run(tmp_path, BASE_SPEC.replace("*-*-* 03:00:00", "every tuesday"))
    assert rc == 2
    assert payload["status"] == "failure"
    assert not (out / "demo.timer").exists()
    log = (tmp_path / "argv.log").read_text(encoding="utf-8")
    assert "systemd-analyze calendar -- every tuesday" in log


def test_a_newline_in_a_value_is_refused(tmp_path: Path) -> None:
    """A newline would start a new unit line: `ExecStartPre=` smuggled in through a field."""
    rc, _, out = _run(tmp_path, BASE_SPEC + 'description = "x\\nExecStartPre=/bin/evil"\n')
    assert rc == 2
    assert not out.exists()


def test_an_unknown_key_is_refused(tmp_path: Path) -> None:
    rc, _, _ = _run(tmp_path, BASE_SPEC + 'oncalendar = "daily"\n')
    assert rc == 2


def test_an_existing_unit_is_not_overwritten_without_overwrite(tmp_path: Path) -> None:
    out = tmp_path / "units"
    out.mkdir()
    (out / "demo.service").write_text("mine\n", encoding="utf-8")
    rc, _, _ = _run(tmp_path, BASE_SPEC)
    assert rc == 2
    assert (out / "demo.service").read_text(encoding="utf-8") == "mine\n"
    assert not (out / "demo.timer").exists()
    rc, _, _ = _run(tmp_path, BASE_SPEC, "--overwrite")
    assert rc == 0
    assert "ExecStart=/bin/true" in (out / "demo.service").read_text(encoding="utf-8")


def test_a_failed_enable_is_status_two(tmp_path: Path) -> None:
    rc, payload, _ = _run(tmp_path, BASE_SPEC, "--enable", FAKE_SYSTEMCTL_RC="1")
    assert rc == 2
    assert payload["status"] == "failure"


def test_docstring_example_for_system_directory_uses_system_mode() -> None:
    """systemd.unit(5) lists /etc/systemd/system only in the system unit search path, so
    an example that writes there and enables must pass --system, not the --user default."""
    result = run_script(SCRIPT_PATH, "--help")
    assert result.returncode == 0
    doc = (SCRIPT_PATH.read_text(encoding="utf-8").split('"""')[1]).replace("\\\n", "")
    example = next(line for line in doc.splitlines() if "--output /etc/systemd/system/" in line)
    assert "--enable" in example
    assert "--system" in example


def test_header_examples_paste_into_a_shell() -> None:
    """A continued example line ends in one backslash, as a shell reads it, not two."""
    lines = SCRIPT_PATH.read_text(encoding="utf-8").splitlines()
    assert [line for line in lines if line.endswith("\\\\")] == []


@pytest.mark.requires("bash")  # runs snapshot.sh
def test_the_spec_example_runs_a_command_snapshot_sh_accepts(tmp_path: Path) -> None:
    """The header's example spec builds, and its `exec` is a snapshot.sh command line that
    snapshot.sh accepts (with --dry-run and a stand-in restic): `--target` is no option of it."""
    doc = SCRIPT_PATH.read_text(encoding="utf-8")
    spec_lines = doc.split("Spec format (`backup.toml`):\n\n", 1)[1].split("\n\nThe timer", 1)[0]
    spec = "\n".join(line.removeprefix("    ") for line in spec_lines.splitlines())
    (tmp_path / "backup.toml").write_text(spec + "\n", encoding="utf-8")
    built = run_script(
        SCRIPT_PATH, "--spec", str(tmp_path / "backup.toml"), "--output", str(tmp_path), "-n"
    )
    assert built.returncode == 0, built.stderr
    exec_line = next(line for line in spec.splitlines() if line.startswith("exec"))
    words = exec_line.split("=", 1)[1].strip().strip('"').split()
    assert words[0].endswith("/snapshot.sh")
    bin_dir = tmp_path / "bin"
    stand_in(bin_dir, "restic", "import sys\nsys.exit(0)\n")
    env = {**os.environ, "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}"}
    snapshot = REPO_ROOT / "scripts" / "backup" / "snapshot.sh"
    ran = subprocess.run(  # noqa: S603 - argv list, the repository's own script
        [str(snapshot), "--dry-run", *words[1:]],
        check=False,
        capture_output=True,
        text=True,
        env=env,
        cwd=tmp_path,
    )
    assert ran.returncode == 0, ran.stdout + ran.stderr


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
    # answering False, and the run ended in a traceback.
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


@pytest.mark.parametrize(
    "line",
    [
        'A = "x\\nExecStartPre=/bin/evil"',
        'A = "x\\rExecStartPre=/bin/evil"',
        'A = "tab\\u000bvertical"',
        'A = "bell\\u0007"',
        'A = "del\\u007f"',
    ],
)
def test_a_control_character_in_an_environment_value_is_refused(tmp_path: Path, line: str) -> None:
    # systemd.syntax(7): a unit file is read line by line, and a newline in a value starts a
    # new line, so `ExecStartPre=` would become a directive of its own. No control character
    # can be written into a unit file safely; each is refused, naming the key.
    rc, payload, out = _run(tmp_path, BASE_SPEC + f"[environment]\n{line}\n")
    assert rc == 2
    assert "'A'" in " ".join(cast("list[str]", payload["errors"]))
    assert not (out / "demo.service").exists()


@pytest.mark.parametrize("key", ["description", "exec", "user", "working_directory"])
def test_a_control_character_in_any_unit_value_is_refused(tmp_path: Path, key: str) -> None:
    spec = BASE_SPEC.replace('exec = "/bin/true"\n', "") if key == "exec" else BASE_SPEC
    rc, payload, out = _run(tmp_path, spec + f'{key} = "a\\u001bb"\n')
    assert rc == 2
    assert f"'{key}'" in " ".join(cast("list[str]", payload["errors"]))
    assert not (out / "demo.service").exists()


def test_dry_run_writes_no_unit_and_changes_nothing(tmp_path: Path) -> None:
    out = tmp_path / "units"
    out.mkdir()
    (out / "demo.service").write_text("old\n", encoding="utf-8")
    before = tree_snapshot(out)
    rc, _, _ = _run(tmp_path, BASE_SPEC, "--dry-run", "--overwrite", "--enable")
    assert rc == 0
    assert tree_snapshot(out) == before


# systemd.syntax(7): "Lines ending in a backslash are concatenated with the following line".
# systemd's config_parse (src/shared/conf-parser.c) toggles `escaped` at each backslash, so a
# line ends in a continuation when it ends in an odd number of them; an even number is escaped
# backslashes.
_TRAILING_KEYS = ("description", "exec", "user", "working_directory", "on_calendar")


@pytest.mark.parametrize("key", _TRAILING_KEYS)
@pytest.mark.parametrize("tail", ["\\", "\\\\\\"])
def test_a_value_ending_in_an_odd_number_of_backslashes_is_refused(
    tmp_path: Path, key: str, tail: str
) -> None:
    """The reviewer's case: `ExecStart=/bin/true \\` swallowed `User=alice`, so the unit would
    run as root."""
    values = {
        "name": "demo",
        "exec": "/bin/true",
        "on_calendar": "*-*-* 03:00:00",
        "user": "alice",
        "working_directory": "/srv",
        "description": "d",
    }
    values[key] = values[key] + tail
    spec = "".join(f"{k} = {json.dumps(v)}\n" for k, v in values.items())
    rc, payload, out = _run(tmp_path, spec)
    assert rc == 2
    errors = cast("list[str]", payload["errors"])
    assert any(key in e and "backslash" in e for e in errors), errors
    assert not out.exists() or not any(out.iterdir())


def test_a_value_ending_in_an_escaped_backslash_is_written_as_given(tmp_path: Path) -> None:
    spec = 'name = "demo"\nexec = "/bin/echo a\\\\\\\\"\non_calendar = "*-*-* 03:00:00"\n'
    rc, _, out = _run(tmp_path, spec)
    assert rc == 0
    service = (out / "demo.service").read_text(encoding="utf-8")
    assert "ExecStart=/bin/echo a\\\\\n" in service


@pytest.mark.parametrize("overwrite", [False, True])
@pytest.mark.parametrize("linked", ["demo.timer", "demo.service"])
def test_a_refused_destination_leaves_neither_unit(
    tmp_path: Path, linked: str, *, overwrite: bool
) -> None:
    """The reviewer's case: the .service was written, then the dangling-symlink .timer was
    refused, leaving half a pair. Both destinations are checked before either is written."""
    out = tmp_path / "units"
    out.mkdir()
    (out / linked).symlink_to(tmp_path / "nowhere")
    before = tree_snapshot(out)
    rc, payload, _ = _run(tmp_path, BASE_SPEC, *(["--overwrite"] if overwrite else []))
    assert rc == 2
    assert any("symbolic link" in e for e in cast("list[str]", payload["errors"]))
    assert tree_snapshot(out) == before
    assert not (tmp_path / "nowhere").exists()
