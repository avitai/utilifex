"""Tests for `scripts/automation/ansible-playbook-preflight.py`.

`ssh` and `ansible-playbook` are stand-ins first on PATH: the stand-in ssh records the target and
port it was given and fails for the hosts named in FAKE_DOWN.
"""

from __future__ import annotations

import json
import os
from pathlib import Path

import pytest

from script_runner import run_script, stand_in

REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPT_PATH = REPO_ROOT / "scripts" / "automation" / "ansible-playbook-preflight.py"

_FAKE_SSH = r"""
import json, os, sys
args = sys.argv[1:]
target = args[args.index("--") + 1]
port = args[args.index("-p") + 1]
with open(os.environ["ARGV_LOG"], "a") as log:
    log.write(json.dumps({"target": target, "port": port}) + "\n")
host = target.split("@")[-1]
if host in os.environ.get("FAKE_DOWN", "").split(","):
    sys.stderr.write("ssh: connect to host " + host + " port 22: Connection refused\n")
    sys.exit(255)
"""

_FAKE_ANSIBLE = r"""
import os, sys
sys.stderr.write(os.environ.get("FAKE_ANSIBLE_ERR", ""))
sys.exit(int(os.environ.get("FAKE_ANSIBLE_RC", "0")))
"""


def _run(tmp_path: Path, inventory: str, *args: str, **fake: str) -> tuple[int, dict[str, object]]:
    bin_dir = tmp_path / "bin"
    for name, body in (("ssh", _FAKE_SSH), ("ansible-playbook", _FAKE_ANSIBLE)):
        stand_in(bin_dir, name, body)
    inv = tmp_path / "hosts.ini"
    inv.write_text(inventory, encoding="utf-8")
    env = {
        **os.environ,
        "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}",
        "ARGV_LOG": str(tmp_path / "argv.log"),
        **fake,
    }
    report = tmp_path / "r.json"
    result = run_script(
        SCRIPT_PATH, "--inventory", str(inv), *args, "--json-report", str(report), env=env
    )
    payload: dict[str, object] = json.loads(report.read_text(encoding="utf-8"))
    return result.returncode, payload


def _pinged(tmp_path: Path) -> list[dict[str, str]]:
    log = tmp_path / "argv.log"
    if not log.is_file():
        return []
    return [json.loads(line) for line in log.read_text(encoding="utf-8").splitlines()]


def _counts(payload: dict[str, object]) -> dict[str, int]:
    counts = payload["counts"]
    assert isinstance(counts, dict)
    return counts  # type: ignore[return-value]


def test_help_exits_zero() -> None:
    result = run_script(SCRIPT_PATH, "--help")
    assert result.returncode == 0
    assert "inventory" in result.stdout.lower()


def test_missing_inventory_errors(tmp_path: Path) -> None:
    result = run_script(SCRIPT_PATH, "--inventory", str(tmp_path / "missing.ini"))
    assert result.returncode == 2


def test_dry_run_skips_ssh(tmp_path: Path) -> None:
    rc, payload = _run(tmp_path, "[a]\nfake-host-1\nfake-host-2\n", "--dry-run")
    assert rc == 0
    assert payload["status"] == "dry-run"
    assert _counts(payload)["hosts_total"] == 2
    assert _counts(payload)["hosts_selected"] == 2
    assert _pinged(tmp_path) == []


def test_every_host_is_pinged_once_with_its_user_and_port(tmp_path: Path) -> None:
    inventory = "[web]\nweb1 ansible_user=ubuntu ansible_port=2222\nh1\n[db]\nh1\nh2\n"
    rc, payload = _run(tmp_path, inventory)
    assert rc == 0
    pinged = sorted(_pinged(tmp_path), key=lambda p: p["target"])
    assert pinged == [
        {"target": "h1", "port": "22"},
        {"target": "h2", "port": "22"},
        {"target": "ubuntu@web1", "port": "2222"},
    ]
    assert _counts(payload)["hosts_reachable"] == 3


def test_vars_and_children_sections_are_not_hosts(tmp_path: Path) -> None:
    """Ansible's INI inventory: `[g:vars]` holds variables for group g and `[g:children]`
    names member groups. Neither line is a host to ping."""
    inventory = (
        "[web]\nweb1\n[db]\ndb1\n[prod:children]\nweb\ndb\n[prod:vars]\nansible_user=deploy\n"
    )
    rc, payload = _run(tmp_path, inventory)
    assert rc == 0
    targets = sorted(p["target"] for p in _pinged(tmp_path))
    assert targets == ["deploy@db1", "deploy@web1"]
    assert _counts(payload)["hosts_total"] == 2


def test_limit_to_a_parent_group_selects_its_children(tmp_path: Path) -> None:
    inventory = "[web]\nweb1\n[db]\ndb1\n[other]\nx1\n[prod:children]\nweb\ndb\n"
    rc, _ = _run(tmp_path, inventory, "--limit", "prod")
    assert rc == 0
    assert sorted(p["target"] for p in _pinged(tmp_path)) == ["db1", "web1"]


def test_ansible_host_is_the_address_ssh_connects_to(tmp_path: Path) -> None:
    rc, _ = _run(tmp_path, "[web]\nweb1 ansible_host=10.0.0.5 ansible_user=ops\n")
    assert rc == 0
    assert _pinged(tmp_path) == [{"target": "ops@10.0.0.5", "port": "22"}]


def test_a_limit_that_matches_nothing_is_status_two(tmp_path: Path) -> None:
    rc, payload = _run(tmp_path, "[a]\nx\n", "--limit", "nosuchgroup")
    assert rc == 2
    assert payload["status"] == "failure"
    assert _pinged(tmp_path) == []


def test_an_unreachable_host_is_a_finding(tmp_path: Path) -> None:
    rc, payload = _run(tmp_path, "[a]\nx\ny\n", FAKE_DOWN="y")
    assert rc == 1
    assert _counts(payload)["hosts_unreachable"] == 1


def test_a_host_name_starting_with_a_dash_is_refused(tmp_path: Path) -> None:
    rc, _ = _run(tmp_path, "[a]\n-oProxyCommand=touch_x\n")
    assert rc == 2
    assert _pinged(tmp_path) == []


def test_a_playbook_syntax_error_is_a_finding_other_failures_status_two(tmp_path: Path) -> None:
    """ansible-playbook exits 4 for a parser error, 5 for bad options."""
    playbook = tmp_path / "site.yml"
    playbook.write_text("- hosts: all\n", encoding="utf-8")
    rc, _ = _run(tmp_path, "[a]\nx\n", "--playbook", str(playbook), FAKE_ANSIBLE_RC="4")
    assert rc == 1
    rc, _ = _run(tmp_path, "[a]\nx\n", "--playbook", str(playbook), FAKE_ANSIBLE_RC="5")
    assert rc == 2
    rc, payload = _run(tmp_path, "[a]\nx\n", "--playbook", str(playbook))
    assert rc == 0
    assert _counts(payload)["playbook_ok"] == 1


def test_a_timeout_too_large_to_wait_for_is_a_usage_error(tmp_path: Path) -> None:
    inventory = tmp_path / "hosts.ini"
    inventory.write_text("web1\n", encoding="utf-8")
    # 2^63 overflows subprocess's wait (OverflowError): it must be refused as a usage error.
    result = run_script(SCRIPT_PATH, "--inventory", str(inventory), "--timeout", str(2**63))

    assert result.returncode == 2
    assert "--timeout" in result.stderr
    assert "Traceback" not in result.stderr


def test_header_examples_paste_into_a_shell() -> None:
    """A continued example line ends in one backslash, as a shell reads it, not two."""
    lines = SCRIPT_PATH.read_text(encoding="utf-8").splitlines()
    assert [line for line in lines if line.endswith("\\\\")] == []


@pytest.mark.parametrize(
    "args",
    [
        ["--inventory", "{long}"],
        ["--inventory", "{inv}", "--playbook", "{long}"],
    ],
    ids=["inventory", "playbook"],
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
