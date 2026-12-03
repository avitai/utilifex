"""Tests for `scripts/docker/image-size-auditor.py`, run from its command line.

`docker history --no-trunc --human=false --format '{{json .}}' IMAGE` prints one JSON object per
layer with "ID", "CreatedBy" and "Size", the size as a whole number of bytes, for example (from
a real image on the development host):

    {"Comment":"","CreatedAt":"2019-06-20T10:15:48-07:00","CreatedBy":"/bin/sh -c #(nop) COPY
    file:da73... in /etc/bash.bashrc ","CreatedSince":"...","ID":"\\u003cmissing\\u003e",
    "Size":"1766"}

A stand-in `docker` first on PATH prints rows of that shape.
"""

from __future__ import annotations

import importlib.util
import json
import os
import sys
from pathlib import Path

import pytest

from script_runner import run_script, stand_in

REPO_ROOT = Path(__file__).resolve().parents[3]
SCRIPT_PATH = REPO_ROOT / "scripts" / "docker" / "image-size-auditor.py"


def _stand_in_docker(tmp_path: Path, *lines: str, status: int = 0) -> dict[str, str]:
    """Place a `docker` first on PATH whose `history` prints LINES and exits with STATUS."""
    bin_dir = tmp_path / "bin"
    (tmp_path / "history.out").write_text("".join(f"{line}\n" for line in lines), "utf-8")
    stand_in(
        bin_dir,
        "docker",
        f'cat "{tmp_path / "history.out"}"\nexit {status}\n',
        interpreter="/bin/sh",
    )
    return {**os.environ, "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}"}


def _row(created_by: str, size: str = "1024") -> str:
    return json.dumps({"ID": "sha256:a", "CreatedBy": created_by, "Size": size})


def _audit(
    tmp_path: Path, *lines: str, args: tuple[str, ...] = ()
) -> tuple[int, dict[str, object]]:
    env = _stand_in_docker(tmp_path, *lines)
    report = tmp_path / "r.json"
    result = run_script(SCRIPT_PATH, "--image", "x:1", *args, "--json-report", str(report), env=env)
    return result.returncode, json.loads(report.read_text(encoding="utf-8"))


def _patterns(payload: dict[str, object]) -> set[str]:
    warnings = payload["warnings"]
    assert isinstance(warnings, list)
    return {str(w).split(" ")[1].rstrip(":") for w in warnings}  # pyright: ignore[reportUnknownVariableType, reportUnknownArgumentType]


@pytest.mark.parametrize(
    ("created_by", "pattern"),
    [
        ("/bin/sh -c apt-get update && apt-get install -y curl", "apt-cache-not-cleaned"),
        ("/bin/sh -c pip install Flask", "pip-cache-not-disabled"),
        ("/bin/sh -c chmod -R 755 /app", "chmod-recursive"),
        ("COPY .cache /root/.cache # buildkit", "dotcache-copied"),
        ("/bin/sh -c #(nop) COPY dir:3f9a in /root/.cache ", "dotcache-copied"),
        ("COPY __pycache__ /app/__pycache__ # buildkit", "pycache-copied"),
        ("COPY . /app/.git # buildkit", "dotgit-copied"),
        ("/bin/sh -c npm install", "npm-cache-not-pruned"),
        ("/bin/sh -c yarn install --frozen-lockfile", "yarn-cache-not-cleaned"),
        ("/bin/sh -c chown -R app:app /srv", "chown-recursive"),
        # The header line of a key file, with no key after it. It is written in two pieces so
        # that the secret scanners in the commit hooks do not read this fixture as a key.
        ("/bin/sh -c echo '-----BEGIN RSA " + "PRIVATE KEY-----' > /k", "secret-private-key"),
        ("/bin/sh -c export AWS_SECRET_ACCESS_KEY=x", "secret-private-key"),
    ],
)
def test_a_wasteful_layer_is_a_finding(tmp_path: Path, created_by: str, pattern: str) -> None:
    rc, payload = _audit(tmp_path, _row(created_by))
    assert rc == 1
    assert pattern in _patterns(payload)
    assert payload["status"] == "failure"


@pytest.mark.parametrize(
    "created_by",
    [
        "/bin/sh -c apt-get update && apt-get install -y curl && rm -rf /var/lib/apt/lists/*",
        "/bin/sh -c pip install --no-cache-dir Flask",
        "/bin/sh -c rm -rf ~/.cache",
        "/bin/sh -c rm -rf /root/.cache/pip",
        "/bin/sh -c find / -name __pycache__ -exec rm -rf {} +",
        "/bin/sh -c #(nop) COPY file:da73 in /etc/bash.bashrc ",
    ],
)
def test_a_clean_or_cleaning_layer_is_not_a_finding(tmp_path: Path, created_by: str) -> None:
    rc, payload = _audit(tmp_path, _row(created_by))
    assert rc == 0
    assert payload["warnings"] == []


def test_fail_on_never_reports_findings_and_exits_0(tmp_path: Path) -> None:
    rc, payload = _audit(
        tmp_path, _row("/bin/sh -c chmod -R 755 /app"), args=("--fail-on", "never")
    )
    assert rc == 0
    assert payload["counts"]["findings"] == 1  # pyright: ignore[reportIndexIssue]


def test_total_bytes_is_the_sum_of_exact_sizes(tmp_path: Path) -> None:
    rc, payload = _audit(tmp_path, _row("RUN true", "723312616"), _row("RUN true", "1766"))
    assert rc == 0
    assert payload["counts"]["total_bytes"] == 723312616 + 1766  # pyright: ignore[reportIndexIssue]
    assert payload["counts"]["layer_count"] == 2  # pyright: ignore[reportIndexIssue]


def test_a_history_line_that_is_not_json_exits_2(tmp_path: Path) -> None:
    rc, payload = _audit(tmp_path, _row("RUN true"), "not json")
    assert rc == 2
    assert payload["status"] == "failure"


@pytest.mark.parametrize("size", ["723MB", "", "-1"])
def test_a_size_that_is_not_whole_bytes_exits_2(tmp_path: Path, size: str) -> None:
    rc, _ = _audit(tmp_path, _row("RUN true", size))
    assert rc == 2


def test_an_empty_history_exits_2(tmp_path: Path) -> None:
    rc, _ = _audit(tmp_path)
    assert rc == 2


def test_a_failing_docker_history_exits_2(tmp_path: Path) -> None:
    env = _stand_in_docker(tmp_path, status=1)
    report = tmp_path / "r.json"
    result = run_script(SCRIPT_PATH, "--image", "x:1", "--json-report", str(report), env=env)
    assert result.returncode == 2
    assert json.loads(report.read_text(encoding="utf-8"))["status"] == "failure"


def test_help_exits_zero() -> None:
    result = run_script(SCRIPT_PATH, "--help")
    assert result.returncode == 0
    assert "--image" in result.stdout


def test_missing_image_errors(tmp_path: Path) -> None:
    result = run_script(SCRIPT_PATH, "--json-report", str(tmp_path / "r.json"))
    assert result.returncode == 2


def test_dry_run_skips_docker(tmp_path: Path) -> None:
    env = _stand_in_docker(tmp_path, status=1)
    report = tmp_path / "r.json"
    result = run_script(
        SCRIPT_PATH, "--image", "nginx:1.25", "--dry-run", "--json-report", str(report), env=env
    )
    assert result.returncode == 0, result.stderr
    payload = json.loads(report.read_text(encoding="utf-8"))
    assert payload["status"] == "dry-run"
    assert payload["params"]["image"] == "nginx:1.25"


def test_unknown_fail_on_is_refused(tmp_path: Path) -> None:
    env = _stand_in_docker(tmp_path, _row("RUN pip install flask"))
    result = run_script(SCRIPT_PATH, "--image", "x:1", "--fail-on", "suspects", env=env)
    assert result.returncode == 2
    assert "--fail-on" in result.stdout + result.stderr


def test_docstring_examples_pass_the_image_as_an_option() -> None:
    spec = importlib.util.spec_from_file_location("image_size_auditor_doc", SCRIPT_PATH)
    assert spec is not None
    assert spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module  # dataclasses look their module up while the class is built
    spec.loader.exec_module(module)
    examples = [
        line.strip()
        for line in (module.__doc__ or "").splitlines()
        if line.strip().startswith("image-size-auditor.py")
    ]
    assert examples
    for line in examples:
        assert line.split()[1] == "--image", line


def test_a_timeout_too_large_to_wait_for_is_a_usage_error(tmp_path: Path) -> None:
    env = _stand_in_docker(tmp_path, _row("/bin/sh -c echo"))
    # 2^63 overflows subprocess's wait (OverflowError): it must be refused as a usage error.
    result = run_script(SCRIPT_PATH, "--image", "x:1", "--timeout", str(2**63), env=env)

    assert result.returncode == 2
    assert "--timeout" in result.stderr
    assert "Traceback" not in result.stderr


def test_top_shows_the_n_largest_layers_largest_first(tmp_path: Path) -> None:
    env = _stand_in_docker(
        tmp_path,
        _row("RUN small", "10"),
        _row("RUN biggest", "3000000"),
        _row("RUN middle", "20000"),
    )
    result = run_script(SCRIPT_PATH, "--image", "x:1", "--top", "2", env=env)
    assert result.returncode == 0, result.stderr
    output = result.stdout + result.stderr
    assert "top 2 layers:" in output
    assert output.index("RUN biggest") < output.index("RUN middle")
    assert "RUN small" not in output


def test_no_docker_on_path_exits_2_naming_it(tmp_path: Path) -> None:
    (tmp_path / "empty").mkdir()
    report = tmp_path / "r.json"
    env = {**os.environ, "PATH": str(tmp_path / "empty")}
    result = run_script(SCRIPT_PATH, "--image", "x:1", "--json-report", str(report), env=env)
    assert result.returncode == 2
    assert "docker is not installed" in result.stderr
    assert json.loads(report.read_text(encoding="utf-8"))["status"] == "failure"


def test_a_docker_history_that_outlasts_timeout_exits_2(tmp_path: Path) -> None:
    bin_dir = tmp_path / "bin"
    stand_in(bin_dir, "docker", "exec sleep 30\n", interpreter="/bin/sh")
    env = {**os.environ, "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}"}
    result = run_script(SCRIPT_PATH, "--image", "x:1", "--timeout", "1", env=env)
    assert result.returncode == 2
    assert "timed out after 1s" in result.stderr


def test_an_image_that_looks_like_an_option_reaches_docker_after_the_separator(
    tmp_path: Path,
) -> None:
    # docker's CLI parses flags with pflag: "Flag parsing stops after the terminator '--'". An
    # --image of "--format=x" before it would reach `docker history` as its own --format.
    bin_dir = tmp_path / "bin"
    record = tmp_path / "argv.json"
    stand_in(
        bin_dir,
        "docker",
        f"import json, sys\nopen({str(record)!r}, 'w').write(json.dumps(sys.argv[1:]))\n"
        f"print(json.dumps({{'ID': 'sha256:a', 'CreatedBy': 'x', 'Size': '1'}}))\n",
    )
    env = {**os.environ, "PATH": f"{bin_dir}{os.pathsep}{os.environ['PATH']}"}
    done = run_script(SCRIPT_PATH, "--image=--format=x", env=env)
    assert done.returncode == 0, done.stderr
    argv = json.loads(record.read_text(encoding="utf-8"))
    assert argv[-2:] == ["--", "--format=x"]
