"""Rules the GitHub workflows keep: the release workflow, called workflows and run steps.

publish.yml follows substrax's release workflow (v0.1.43, `.github/workflows/publish.yml`): a
release runs the whole of ci.yml on the released commit and publishes the distributions its gates
built, the artifact `python-package-distributions`, with PyPI trusted publishing.
"""

from __future__ import annotations

import re
from pathlib import Path
from typing import Any, cast

import yaml

ROOT = Path(__file__).resolve().parents[2]
WORKFLOWS = ROOT / ".github" / "workflows"
PUBLISH = WORKFLOWS / "publish.yml"
ARTIFACT = "python-package-distributions"
PUBLISH_ACTION = "pypa/gh-action-pypi-publish"
# GitHub's levels of a token permission, lowest first.
_LEVELS = {"none": 0, "read": 1, "write": 2}


def _load(path: Path) -> dict[Any, Any]:
    loaded: object = yaml.safe_load(path.read_text(encoding="utf-8"))
    assert isinstance(loaded, dict)
    return cast("dict[Any, Any]", loaded)


def _triggers(workflow: dict[Any, Any]) -> dict[str, Any]:
    # YAML 1.1 reads the bare key `on` as the boolean true.
    found: object = workflow.get("on", workflow.get(True))
    assert isinstance(found, dict)
    return cast("dict[str, Any]", found)


def _steps(job: dict[str, Any]) -> list[dict[str, Any]]:
    return list(job.get("steps", []))


def _action(step: dict[str, Any]) -> str:
    return str(step.get("uses", "")).split("@", 1)[0]


def _permissions(granted: object) -> dict[str, int]:
    """A `permissions:` value as each scope's level; read-all and write-all name every scope."""
    if granted in ("read-all", "write-all"):
        return {"*": _LEVELS[str(granted).removesuffix("-all")]}
    assert isinstance(granted, dict)
    levels = cast("dict[str, str]", granted)
    return {str(scope): _LEVELS[str(level)] for scope, level in levels.items()}


def _asked(workflow: dict[Any, Any]) -> dict[str, int]:
    """Every permission a workflow's jobs ask for, at the highest level any asks for it."""
    asked: dict[str, int] = {}
    for granted in [
        workflow.get("permissions", {}),
        *(job.get("permissions", {}) for job in workflow["jobs"].values()),
    ]:
        for scope, level in _permissions(granted).items():
            asked[scope] = max(asked.get(scope, 0), level)
    return asked


def _short_of(caller: dict[str, int], asked: dict[str, int]) -> dict[str, int]:
    """The permissions `asked` holds above what `caller` grants."""
    every = caller.get("*", 0)
    return {s: lv for s, lv in asked.items() if lv > caller.get(s, every) and lv > 0}


def _local_calls() -> list[tuple[str, str, dict[str, int], Path]]:
    """Each job that calls a workflow of this repository: its file, its name, what it grants."""
    calls: list[tuple[str, str, dict[str, int], Path]] = []
    for path in sorted(WORKFLOWS.glob("*.yml")):
        workflow = _load(path)
        for name, job in workflow["jobs"].items():
            uses = str(job.get("uses", ""))
            if uses.startswith("./.github/workflows/"):
                granted = job.get("permissions", workflow.get("permissions", "write-all"))
                calls.append((path.name, name, _permissions(granted), ROOT / uses))
    return calls


def test_a_job_that_calls_a_workflow_grants_every_permission_its_jobs_ask_for() -> None:
    # A called job holds no more than its caller grants, and a run whose called job asks for more
    # fails before it starts (macos.yml, on ci.yml's already_tested job).
    calls = _local_calls()
    short = {
        f"{file}:{name}": _short_of(granted, _asked(_load(called)))
        for file, name, granted, called in calls
    }

    assert {(file, name) for file, name, _, _ in calls} >= {
        ("macos.yml", "tests"),
        ("publish.yml", "validate"),
    }
    assert {call: missing for call, missing in short.items() if missing} == {}


def test_the_permission_check_finds_a_caller_that_grants_too_little() -> None:
    asked = _asked(
        {"permissions": {"contents": "read"}, "jobs": {"a": {"permissions": {"checks": "read"}}}}
    )

    assert _short_of(_permissions({"contents": "read"}), asked) == {"checks": 1}
    assert _short_of(_permissions({"contents": "read", "checks": "write"}), asked) == {}
    assert _short_of(_permissions("read-all"), asked) == {}
    assert _short_of(_permissions({}), asked) == {"contents": 1, "checks": 1}


# A value from the event that triggered a run is text someone else chose: it reaches a step's shell
# only through `env:`, never written into the script by the expression syntax (GitHub's
# "Security hardening for GitHub Actions", script injections).
_EVENT_IN_SCRIPT = re.compile(
    r"\$\{\{[^}]*\bgithub\.event\b[^}]*\}\}|\$\{\{[^}]*\binputs\.[^}]*\}\}"
)


def _event_values_in_scripts(workflow: dict[Any, Any]) -> list[str]:
    return [
        f"{name}: {step.get('name', step.get('run', ''))!s}"
        for name, job in workflow.get("jobs", {}).items()
        for step in _steps(job)
        if _EVENT_IN_SCRIPT.search(str(step.get("run", "")))
    ]


def test_no_step_writes_an_event_or_input_value_into_its_script() -> None:
    workflows = sorted(WORKFLOWS.glob("*.yml"))
    found = [
        f"{path.name}: {hit}" for path in workflows for hit in _event_values_in_scripts(_load(path))
    ]

    assert len(workflows) >= 8
    assert found == []


def test_the_script_check_finds_an_event_value_and_an_input_in_a_run_step() -> None:
    workflow = {
        "jobs": {
            "a": {
                "steps": [
                    {"name": "title", "run": 'echo "${{ github.event.pull_request.title }}"'},
                    {"name": "tag", "run": "git tag ${{ inputs.version_tag }}"},
                    {"name": "safe", "env": {"T": "${{ inputs.version_tag }}"}, "run": 'echo "$T"'},
                ]
            }
        }
    }

    assert _event_values_in_scripts(workflow) == ["a: title", "a: tag"]


def test_publish_runs_on_a_published_release_and_on_demand_for_each_target() -> None:
    triggers = _triggers(_load(PUBLISH))
    target = triggers["workflow_dispatch"]["inputs"]["target"]

    assert triggers["release"] == {"types": ["published"]}
    assert target["type"] == "choice"
    assert target["options"] == ["testpypi", "pypi", "github-release"]
    assert target["default"] == "testpypi"
    assert set(_triggers(_load(WORKFLOWS / "ci.yml"))) >= {"workflow_call"}


# A line of a run step that builds distributions; a comment that names the command is not one.
_BUILDS = re.compile(r"^\s*(?:uv build|python3? -m build|hatch build)\b", re.MULTILINE)


def test_the_build_check_finds_a_build_command_and_not_a_comment_naming_one() -> None:
    assert _BUILDS.search("set -e\n  uv build --python 3.12\n")
    assert _BUILDS.search("python -m build\n")
    assert not _BUILDS.search("# the .gitignore uv build writes\n")


def test_publish_runs_the_whole_of_ci_first_and_ships_its_distributions() -> None:
    jobs = _load(PUBLISH)["jobs"]
    downloads = [
        step["with"]
        for job in jobs.values()
        for step in _steps(job)
        if _action(step) == "actions/download-artifact"
    ]

    assert jobs["validate"]["uses"] == "./.github/workflows/ci.yml"
    # Nothing here builds or checks out: what is published is what CI built and tested.
    assert not [
        s for job in jobs.values() for s in _steps(job) if _BUILDS.search(str(s.get("run")))
    ]
    assert not [s for job in jobs.values() for s in _steps(job) if _action(s) == "actions/checkout"]
    assert len(downloads) == 3
    assert all(d == {"name": ARTIFACT, "path": "dist/"} for d in downloads)
    assert "validate" in jobs["check-release"]["needs"]
    assert "refs/tags/" in str(_steps(jobs["check-release"]))


def test_publish_uses_trusted_publishing_and_no_token() -> None:
    workflow = _load(PUBLISH)
    jobs = workflow["jobs"]
    publishing = {
        name: job
        for name, job in jobs.items()
        if any(_action(step) == PUBLISH_ACTION for step in _steps(job))
    }

    assert workflow["permissions"] == {}
    assert {name: job["environment"]["name"] for name, job in publishing.items()} == {
        "publish-pypi": "pypi",
        "publish-testpypi": "testpypi",
    }
    for job in publishing.values():
        assert job["permissions"] == {"id-token": "write"}
        for step in _steps(job):
            assert not {"password", "user"} & set(step.get("with", {}))
    assert "secrets." not in PUBLISH.read_text(encoding="utf-8")
    assert jobs["create-github-release"]["permissions"] == {"contents": "write"}
    granted = {name: job.get("permissions") for name, job in jobs.items()}
    assert [name for name, given in granted.items() if given is None] == []
