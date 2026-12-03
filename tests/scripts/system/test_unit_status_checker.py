"""Tests for `scripts/system/unit-status-checker.py`, through its command line.

A stand-in `systemctl` first on PATH answers from fixture files, shaped as systemd 255 answers:

- `systemctl show -p ActiveState,... -- nonexistent.service` prints `LoadState=not-found` and
  `ActiveState=inactive` and exits 0 (probed on systemd 255).
- `systemctl --user show ...` with no user bus prints "Failed to connect to bus: No such file or
  directory" on stderr and exits 1 (probed).
- `systemctl show -- 'foo*'` matching no loaded unit prints nothing and exits 0 (probed).
- systemctl(1), EXIT STATUS: "On success, 0 is returned, a non-zero failure code otherwise."
- `systemctl --state=help` lists "Available unit active states:" one per line (probed).
"""

from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Any

from script_runner import example_argvs, run_script, stand_in

REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPT_PATH = REPO_ROOT / "scripts" / "system" / "unit-status-checker.py"

STATE_HELP = """Available unit load states:
stub
loaded
not-found
bad-setting
error
merged
masked

Available unit active states:
active
reloading
inactive
failed
activating
deactivating
maintenance

Available unit file states:
enabled
disabled
"""

# The stand-in: `--state=help` prints the list above; `show ... -- UNIT` prints
# $FIXTURES/UNIT.out to stdout and $FIXTURES/UNIT.err to stderr and exits with the number in
# $FIXTURES/UNIT.rc (0 when absent). `--user` reads $FIXTURES/user/ instead. Every call's
# argv is appended to $FIXTURES/calls, one argument per line, then a blank line.
STAND_IN = r"""for arg in "$@"; do printf '%s\n' "$arg" >> "$FIXTURES/calls"; done
printf '\n' >> "$FIXTURES/calls"
dir="$FIXTURES"
for arg in "$@"; do
  case "$arg" in
    --state=help) cat "$FIXTURES/state-help"; exit 0 ;;
    --user) dir="$FIXTURES/user" ;;
  esac
done
for unit in "$@"; do :; done
[ -f "$dir/$unit.out" ] && cat "$dir/$unit.out"
[ -f "$dir/$unit.err" ] && cat "$dir/$unit.err" >&2
if [ -f "$dir/$unit.rc" ]; then exit "$(cat "$dir/$unit.rc")"; fi
exit 0
"""


def _show(active: str, load: str = "loaded", sub: str = "running") -> str:
    """`systemctl show -p ActiveState,SubState,LoadState,Result,ExecMainStatus` output."""
    return (
        f"Result=success\nExecMainStatus=0\nLoadState={load}\n"
        f"ActiveState={active}\nSubState={sub}\n"
    )


def _stand_in(tmp_path: Path) -> tuple[Path, dict[str, str]]:
    """Install the stand-in systemctl; return the fixtures directory and the environment."""
    fixtures = tmp_path / "fixtures"
    (fixtures / "user").mkdir(parents=True)
    (fixtures / "state-help").write_text(STATE_HELP, encoding="utf-8")
    bin_dir = tmp_path / "bin"
    stand_in(bin_dir, "systemctl", STAND_IN, interpreter="/bin/sh")
    env = {
        **os.environ,
        "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
        "FIXTURES": str(fixtures),
    }
    return fixtures, env


def _unit(fixtures: Path, name: str, *, out: str = "", err: str = "", rc: int = 0) -> None:
    """Record what the stand-in answers for `name`."""
    (fixtures / f"{name}.out").write_text(out, encoding="utf-8")
    if err:
        (fixtures / f"{name}.err").write_text(err, encoding="utf-8")
    (fixtures / f"{name}.rc").write_text(str(rc), encoding="utf-8")


def _run(tmp_path: Path, env: dict[str, str], *args: str) -> tuple[int, dict[str, Any]]:
    """Run the checker with a report; return its exit status and the report."""
    report = tmp_path / "r.json"
    result = run_script(SCRIPT_PATH, *args, "--json-report", str(report), env=env)
    payload: dict[str, Any] = json.loads(report.read_text(encoding="utf-8"))
    return result.returncode, payload


def _calls(fixtures: Path) -> list[list[str]]:
    """The stand-in's calls, each as its argv."""
    text = (fixtures / "calls").read_text(encoding="utf-8") if (fixtures / "calls").exists() else ""
    return [block.split("\n") for block in text.split("\n\n") if block]


def test_help_exits_zero() -> None:
    result = run_script(SCRIPT_PATH, "--help")
    assert result.returncode == 0
    assert "--unit" in result.stdout


def test_no_units_errors(tmp_path: Path) -> None:
    _, env = _stand_in(tmp_path)
    code, payload = _run(tmp_path, env)
    assert code == 2
    assert payload["status"] == "failure"


def test_an_active_unit_exits_0(tmp_path: Path) -> None:
    fixtures, env = _stand_in(tmp_path)
    _unit(fixtures, "nginx.service", out=_show("active"))
    code, payload = _run(tmp_path, env, "--unit", "nginx.service")
    assert code == 0
    assert payload["counts"] == {"units": 1, "failed": 0, "unchecked": 0}
    show = next(c for c in _calls(fixtures) if "show" in c)
    assert show[-2:] == ["--", "nginx.service"]


def test_an_inactive_unit_exits_1(tmp_path: Path) -> None:
    fixtures, env = _stand_in(tmp_path)
    _unit(fixtures, "redis.service", out=_show("inactive", sub="dead"))
    code, payload = _run(tmp_path, env, "--unit", "redis.service")
    assert code == 1
    assert payload["counts"]["failed"] == 1
    assert any("redis.service: ActiveState=inactive" in e for e in payload["errors"])


def test_a_unit_that_is_not_loaded_fails_whatever_its_active_state(tmp_path: Path) -> None:
    fixtures, env = _stand_in(tmp_path)
    _unit(fixtures, "typo.service", out=_show("inactive", load="not-found", sub="dead"))
    code, _ = _run(tmp_path, env, "--unit", "typo.service", "--expected-state", "inactive")
    assert code == 1


def test_a_missing_user_bus_is_could_not_check_not_a_down_unit(tmp_path: Path) -> None:
    fixtures, env = _stand_in(tmp_path)
    _unit(
        fixtures / "user",
        "my.timer",
        err="Failed to connect to bus: No such file or directory\n",
        rc=1,
    )
    code, payload = _run(tmp_path, env, "--user", "--unit", "my.timer")
    assert code == 2
    assert payload["counts"]["unchecked"] == 1
    assert any("Failed to connect to bus" in e for e in payload["errors"])
    show = next(c for c in _calls(fixtures) if "show" in c)
    assert show.index("--user") < show.index("show")


def test_one_unchecked_unit_still_checks_the_rest_then_exits_2(tmp_path: Path) -> None:
    fixtures, env = _stand_in(tmp_path)
    _unit(fixtures, "a.service", err="Failed to get properties: Access denied\n", rc=1)
    _unit(fixtures, "b.service", out=_show("failed", sub="failed"))
    code, payload = _run(tmp_path, env, "--unit", "a.service", "--unit", "b.service")
    assert code == 2
    assert payload["counts"] == {"units": 2, "failed": 1, "unchecked": 1}


def test_output_without_the_state_fields_is_could_not_check(tmp_path: Path) -> None:
    fixtures, env = _stand_in(tmp_path)
    _unit(fixtures, "odd.service", out="")
    code, payload = _run(tmp_path, env, "--unit", "odd.service")
    assert code == 2
    assert any("ActiveState" in e for e in payload["errors"])


def test_a_pattern_in_a_unit_name_is_a_usage_error(tmp_path: Path) -> None:
    # `systemctl show 'ssh*'` shows every loaded unit the pattern matches, or nothing.
    fixtures, env = _stand_in(tmp_path)
    code, _ = _run(tmp_path, env, "--unit", "ssh*")
    assert code == 2
    assert not any("show" in c for c in _calls(fixtures))


def test_an_empty_unit_name_is_a_usage_error(tmp_path: Path) -> None:
    _, env = _stand_in(tmp_path)
    code, _ = _run(tmp_path, env, "--unit", "")
    assert code == 2


def test_an_unknown_expected_state_is_a_usage_error(tmp_path: Path) -> None:
    fixtures, env = _stand_in(tmp_path)
    _unit(fixtures, "nginx.service", out=_show("active"))
    code, payload = _run(tmp_path, env, "--unit", "nginx.service", "--expected-state", "actve")
    assert code == 2
    assert any("actve" in e for e in payload["errors"])


def test_a_warning_from_systemctl_reaches_the_report(tmp_path: Path) -> None:
    fixtures, env = _stand_in(tmp_path)
    _unit(
        fixtures,
        "bad name",
        out=_show("inactive", load="not-found", sub="dead"),
        err='Invalid unit name "bad name" escaped as "bad\\x20name".\n',
    )
    code, payload = _run(tmp_path, env, "--unit", "bad name")
    assert code == 1
    assert any("Invalid unit name" in w for w in payload["warnings"])


def test_a_unit_name_with_a_leading_dash_is_passed_after_the_separator(tmp_path: Path) -> None:
    # Control: the old script passed `--` as well; this guards it.
    fixtures, env = _stand_in(tmp_path)
    _unit(fixtures, "-h", out=_show("active"))
    code, _ = _run(tmp_path, env, "--unit=-h")
    assert code == 0
    show = next(c for c in _calls(fixtures) if "show" in c)
    assert show[show.index("--") + 1] == "-h"


def test_units_file_skips_comments_and_blanks(tmp_path: Path) -> None:
    fixtures, env = _stand_in(tmp_path)
    for name in ("foo.service", "bar.service"):
        _unit(fixtures, name, out=_show("active"))
    units = tmp_path / "units.txt"
    units.write_text("# heading\n\nfoo.service\nbar.service  \n# another\n", encoding="utf-8")
    code, payload = _run(tmp_path, env, "--units-file", str(units))
    assert code == 0
    assert payload["counts"]["units"] == 2


def test_units_file_with_only_comments_errors(tmp_path: Path) -> None:
    _, env = _stand_in(tmp_path)
    units = tmp_path / "u.txt"
    units.write_text("# nothing here\n\n# comment only\n", encoding="utf-8")
    code, _ = _run(tmp_path, env, "--units-file", str(units))
    assert code == 2


def test_a_missing_systemctl_exits_2(tmp_path: Path) -> None:
    empty = tmp_path / "empty"
    empty.mkdir()
    env = {**os.environ, "PATH": str(empty)}
    code, payload = _run(tmp_path, env, "--unit", "nginx.service")
    assert code == 2
    assert any("systemctl" in e for e in payload["errors"])


def test_dry_run_lists_planned_checks_and_runs_no_show(tmp_path: Path) -> None:
    fixtures, env = _stand_in(tmp_path)
    code, payload = _run(
        tmp_path, env, "--unit", "fake.service", "--unit", "another.service", "--dry-run"
    )
    assert code == 0
    assert payload["status"] == "dry-run"
    assert payload["params"]["unit_count"] == "2"
    assert not any("show" in c for c in _calls(fixtures))


def test_the_header_examples_paste_into_a_shell(tmp_path: Path) -> None:
    """bash, given the Examples as the module docstring renders them, runs three commands.

    A stand-in of the script's name, first on PATH, records the words bash passes it; each
    recorded command line then runs against the real script with --dry-run, its files under
    tmp_path instead of /etc/health and /var/log.
    """
    argvs = example_argvs(SCRIPT_PATH, tmp_path)
    assert argvs[1:] == [
        [
            "--units-file",
            "/etc/health/units.txt",
            "--expected-state",
            "active",
            "--json-report=/var/log/health.json",
        ],
        ["--unit", "my-timer.timer", "--expected-state", "active", "--user"],
    ]
    (tmp_path / "units.txt").write_text("nginx.service\n", encoding="utf-8")
    for recorded in argvs:
        argv = [arg.replace("/etc/health/", f"{tmp_path}/") for arg in recorded]
        argv = [arg.replace("/var/log/", f"{tmp_path}/") for arg in argv]
        result = run_script(SCRIPT_PATH, *argv, "--dry-run")
        assert result.returncode == 0, result.stderr
    assert json.loads((tmp_path / "health.json").read_text(encoding="utf-8"))["status"] == "dry-run"
