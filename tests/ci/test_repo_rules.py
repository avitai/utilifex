"""Rules the whole repository keeps, checked over every tracked file."""

from __future__ import annotations

import ast
import json
import re
import shutil
import subprocess
import sys
import tomllib
from pathlib import Path

import pytest
import yaml

from script_runner import repository_with_a_held_script
from utilifex.headers import parse_header, scripts

ROOT = Path(__file__).resolve().parents[2]
# The rules are read over the tracked files, which git lists (tests/prerequisites.py).
pytestmark = pytest.mark.requires("git")
# Built from their code points, so this file holds neither character.
EM_DASH, EN_DASH = chr(0x2014), chr(0x2013)
# Remote hook repositories whose tool the lock also installs, with the locked package and the
# prefix of the repository's release tags (deptry tags a release "0.25.1", not "v0.25.1").
LOCKED_HOOK_TOOLS = {
    "https://github.com/astral-sh/ruff-pre-commit": ("ruff", "v"),
    "https://github.com/RobertCraigie/pyright-python": ("pyright", "v"),
    "https://github.com/shellcheck-py/shellcheck-py": ("shellcheck-py", "v"),
    "https://github.com/fpgmaas/deptry": ("deptry", ""),
}


def _tracked_text_files() -> list[Path]:
    listed = subprocess.run(  # noqa: S603
        ["git", "-C", str(ROOT), "grep", "-I", "-l", "-e", ""],  # noqa: S607
        check=True,
        capture_output=True,
        text=True,
    )
    return [ROOT / name for name in listed.stdout.splitlines() if name != "uv.lock"]


def test_no_tracked_text_holds_an_em_or_en_dash() -> None:
    files = _tracked_text_files()
    found = [
        f"{path.relative_to(ROOT)}:{number}"
        for path in files
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1)
        if EM_DASH in line or EN_DASH in line
    ]

    # A sweep over nothing would pass.
    assert len(files) > 200
    assert found == []


@pytest.mark.parametrize(
    ("repo", "package", "prefix"),
    sorted((repo, package, prefix) for repo, (package, prefix) in LOCKED_HOOK_TOOLS.items()),
)
def test_a_remote_hook_runs_the_locked_version_of_its_tool(
    repo: str, package: str, prefix: str
) -> None:
    config = yaml.safe_load((ROOT / ".pre-commit-config.yaml").read_text(encoding="utf-8"))
    lock = tomllib.loads((ROOT / "uv.lock").read_text(encoding="utf-8"))
    revs = [entry["rev"] for entry in config["repos"] if entry["repo"] == repo]
    locked = [entry["version"] for entry in lock["package"] if entry["name"] == package]

    assert len(locked) == 1, locked
    assert revs == [f"{prefix}{locked[0]}"]


def test_the_commit_hook_and_the_workflows_pin_one_substrax_commit() -> None:
    config = yaml.safe_load((ROOT / ".pre-commit-config.yaml").read_text(encoding="utf-8"))
    hook = [e["rev"] for e in config["repos"] if e["repo"] == "https://github.com/avitai/substrax"]
    workflows = sorted((ROOT / ".github" / "workflows").glob("*.yml"))
    pinned = {
        match.group(1)
        for path in workflows
        for match in re.finditer(r"avitai/substrax/\S+@([0-9a-f]{40})", path.read_text("utf-8"))
    }

    assert len(hook) == 1
    assert pinned == {hook[0]}


def _workflows() -> list[Path]:
    return sorted((ROOT / ".github" / "workflows").glob("*.yml"))


def test_a_workflow_grants_write_permissions_only_to_a_job() -> None:
    # OpenSSF Scorecard, Token-Permissions: the top level is read-only, a job asks for more.
    found: list[str] = []
    for path in _workflows():
        top = yaml.safe_load(path.read_text(encoding="utf-8")).get("permissions")
        if top is None or (isinstance(top, dict) and "write" in top.values()) or top == "write-all":
            found.append(path.name)

    assert len(_workflows()) >= 7
    assert found == []


def test_every_use_of_an_action_pins_one_commit() -> None:
    pins: dict[str, set[str]] = {}
    for path in _workflows():
        for action, commit in re.findall(
            r"uses:\s*([\w.-]+/[\w./-]+)@([0-9a-f]{40})", path.read_text("utf-8")
        ):
            pins.setdefault(action, set()).add(commit)

    assert "actions/checkout" in pins
    assert {action: c for action, c in pins.items() if len(c) > 1} == {}


def test_the_python_classifiers_are_the_versions_ci_tests() -> None:
    project = tomllib.loads((ROOT / "pyproject.toml").read_text(encoding="utf-8"))["project"]
    prefix = "Programming Language :: Python :: 3."
    classified = {
        c.removeprefix("Programming Language :: Python :: ")
        for c in project["classifiers"]
        if c.startswith(prefix)
    }
    ci = yaml.safe_load((ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8"))
    tested = set(json.loads(ci["jobs"]["gates"]["with"]["python-versions"]))
    floor = project["requires-python"].removeprefix(">=")

    assert floor in tested
    assert classified == tested


def _tracked(*pathspecs: str) -> list[Path]:
    listed = subprocess.run(  # noqa: S603
        ["git", "-C", str(ROOT), "ls-files", "--", *pathspecs],  # noqa: S607
        check=True,
        capture_output=True,
        text=True,
    )
    return [ROOT / name for name in listed.stdout.splitlines()]


def _shell_scripts() -> list[Path]:
    return [path for path in _tracked("scripts") if path.suffix == ".sh"]


# A script's command is `utilifex-<category>-<name>`, from its file name: words of lowercase
# letters and digits joined by "-", the form bin/new-script requires of a new name.
KEBAB_CASE = re.compile(r"[a-z0-9]+(?:-[a-z0-9]+)*")


def test_every_script_file_name_is_kebab_case() -> None:
    names = [
        path.relative_to(ROOT).as_posix()
        for path in _tracked("scripts")
        if path.suffix in {".sh", ".py"} and path.parent.parent == ROOT / "scripts"
    ]
    found = [name for name in names if not KEBAB_CASE.fullmatch(Path(name).stem)]

    # The control: the matcher refuses the forms a name must not take.
    assert not KEBAB_CASE.fullmatch("rsync_resumable")
    assert not KEBAB_CASE.fullmatch("Ultra-Copy")
    assert len(names) == 50
    assert found == []


def test_a_shell_script_that_runs_the_clone_interpreter_declares_it() -> None:
    # bin/install.sh makes the environment for a script whose header says
    # `Python-Environment: required`; one that runs .venv/bin/python without saying so would be
    # installed with nothing to run it, and a value but `required` names no rule.
    found: list[str] = []
    declared: list[str] = []
    for path in _shell_scripts():
        text = path.read_text(encoding="utf-8")
        field = parse_header(path).get("Python-Environment")
        if field is not None:
            declared.append(path.name)
        if field not in (None, "required") or (".venv/bin/python" in text) != (field is not None):
            found.append(path.relative_to(ROOT).as_posix())

    assert declared == ["config-validator.sh"]
    assert found == []


def test_every_shell_script_installs_its_traps_before_it_opens_its_log() -> None:
    # The template's order: trap_init first, so nothing a script does runs without its
    # handlers, log_init included.
    template = (ROOT / "lib" / "bash" / "template.sh").read_text(encoding="utf-8")
    assert template.index("\n  trap_init\n") < template.index("\n  log_init ")
    scripts = _shell_scripts()
    found: list[str] = []
    for path in scripts:
        text = path.read_text(encoding="utf-8")
        traps = text.find("\n  trap_init\n")
        log = text.find("\n  log_init ")
        if traps < 0 or log < 0 or traps > log:
            found.append(path.relative_to(ROOT).as_posix())

    # Every script under scripts/<category>/ that is a shell script: a sweep over nothing passes.
    assert len(scripts) >= 30
    assert found == []


def _value_taking_arms(text: str) -> set[str]:
    """The options a script's own parser reads a value for: each `case` arm that calls
    `require_value`, and each option letter followed by `:` in a `getopts` spec."""
    found: set[str] = set()
    lines = text.splitlines()
    for number, line in enumerate(lines):
        if 'require_value "$@"' not in line:
            continue
        # A one-line arm: `--zz) require_value "$@"; ZZ="$2"; shift 2 ;;`.
        inline = re.match(r"\s*([^()#]+)\)\s*require_value", line)
        if inline is not None:
            words = inline.group(1).split("|")
            found.update(w.strip() for w in words if w.strip().startswith("-") and "=" not in w)
            continue
        start = number - 1
        while lines[start].lstrip().startswith("#") or not lines[start].rstrip().endswith(")"):
            start -= 1
        label = [lines[start]]
        while lines[start - 1].rstrip().endswith("\\"):
            start -= 1
            label.insert(0, lines[start])
        words = " ".join(part.strip().rstrip("\\") for part in label).rstrip(")").split("|")
        found.update(w.strip() for w in words if w.strip().startswith("-") and "=" not in w)
    for spec in re.findall(r'getopts "(:?[^"]+)"', text):
        found.update(f"-{letter}" for letter in re.findall(r"([A-Za-z]):", spec.lstrip(":")))
    return {option for option in found if "*" not in option}


def _declared_value_options(text: str) -> set[str] | None:
    match = re.search(r"^args_value_options((?:[^\n]*\\\n)*[^\n]*)$", text, re.MULTILINE)
    if match is None:
        return None
    return set(match.group(1).replace("\\\n", " ").split())


def test_every_shell_script_names_the_options_it_reads_a_value_for() -> None:
    # args_parse_common skips the value of each option named to args_value_options; one left
    # out has its value read as a universal flag (`--source -h` printing the help).
    scripts = _shell_scripts()
    found: list[str] = []
    arms = 0
    for path in scripts:
        text = path.read_text(encoding="utf-8")
        expected = _value_taking_arms(text)
        arms += len(expected)
        declared = _declared_value_options(text)
        if declared != expected:
            found.append(f"{path.relative_to(ROOT)}: declares {declared}, reads {expected}")

    assert len(scripts) >= 30
    # The extractor finds the arms: a parser that changed shape would leave it finding none.
    assert arms >= 100
    assert found == []


# What a suppression is: a shell construct that discards a failure or its message, a broad
# Python except, or a directive that silences a checker. Each carries its reason (docs/style.md,
# "Suppressions carry their reason"): a comment on its own line after it, or a comment line
# directly above it. A directive's codes are not a reason; words after them are.
_SHELL_SUPPRESSION = re.compile(r"\|\|\s*(?:true|:)(?=\s|;|\)|$)|2>\s*/dev/null|\|\|\s*echo\b")
_BROAD_EXCEPT = re.compile(r"^\s*except\s+Exception\s*(?:as\s+\w+\s*)?:")
_DIRECTIVE = re.compile(
    r"#\s*(?:shellcheck\s+disable=[A-Z0-9,]+|noqa(?::\s*[A-Z0-9]+(?:\s*,\s*[A-Z0-9]+)*)?"
    r"|type:\s*ignore(?:\[[^\]]*\])?|pyright:\s*ignore(?:\[[^\]]*\])?)"
)
_WORD = re.compile(r"[A-Za-z][A-Za-z']*")
#: A reason is at least this many words. No linter judges whether a reason is a good one (ruff,
#: shellcheck and pyright check only that a code is named); four words is a mechanical floor that
#: turns away "# ok", "# xx" and "# ok fine", and review judges the rest (docs/style.md).
_MIN_REASON_WORDS = 4


def _has_reason(text: str) -> bool:
    """Whether `text`, a comment with any directive codes removed, holds a reason."""
    return len(_WORD.findall(_DIRECTIVE.sub(" ", text))) >= _MIN_REASON_WORDS


def _is_python(path: Path, text: str) -> bool:
    return path.suffix == ".py" or text.startswith("#!/usr/bin/env python")


def _suppressions(path: Path, text: str) -> list[tuple[int, bool]]:
    """Each suppression in `text` as (line number, whether it carries its reason)."""
    lines = text.splitlines()
    python = _is_python(path, text)
    found: list[tuple[int, bool]] = []
    for number, line in enumerate(lines):
        before = lines[number - 1].strip() if number else ""
        above = before.startswith("#") and _has_reason(before)
        reasons: list[bool] = [
            _has_reason(line[match.end() :]) for match in _DIRECTIVE.finditer(line)
        ]
        constructs: list[re.Match[str]] = []
        if python:
            constructs = [m for m in [_BROAD_EXCEPT.match(line)] if m is not None]
        elif not line.lstrip().startswith("#"):
            constructs = list(_SHELL_SUPPRESSION.finditer(line))
        for match in constructs:
            comment = line.find("#", match.end())
            reasons.append(comment >= 0 and _has_reason(line[comment:]))
        found.extend((number + 1, reason or above) for reason in reasons)
    return found


def test_the_suppression_sweep_finds_one_without_a_reason(tmp_path: Path) -> None:
    """A reason is four words or more: a floor a script can check, not a judge of quality.

    No linter judges a suppression's reason; review does. The rule only turns away a token
    such as "# xx" or "# ok fine" that names no reason at all.
    """
    sample = tmp_path / "sample.sh"
    sample.write_text(
        "cmd || true\n"
        "cmd || true # grep's 1 is no match\n"
        "# the directory may be gone already\n"
        'rm -r -- "$d" 2>/dev/null\n'
        "# shellcheck disable=SC2034\n"
        "# shellcheck disable=SC2034 # read by the sourced helper\n"
        "echo apart\n"
        "cmd || true # xx\n"
        "cmd || true # ok fine\n"
        "cmd || true # it may fail\n",
        encoding="utf-8",
    )
    python = tmp_path / "sample.py"
    python.write_text(
        "x = 1  # noqa: S603\n"
        "x = 1  # noqa: S603 - argv list, no shell\n"
        "except Exception:\n"
        "x = 1  # noqa: S603 - argv list\n",
        encoding="utf-8",
    )
    assert _suppressions(sample, sample.read_text(encoding="utf-8")) == [
        (1, False),
        (2, True),
        (4, True),
        (5, False),
        (6, True),
        (8, False),
        (9, False),
        (10, False),
    ]
    assert _suppressions(python, python.read_text(encoding="utf-8")) == [
        (1, False),
        (2, True),
        (3, False),
        (4, False),
    ]


def test_every_suppression_carries_its_reason() -> None:
    files = [path for path in _tracked("scripts", "lib", "src", "bin") if path.is_file()]
    seen = 0
    found: list[str] = []
    for path in files:
        try:
            text = path.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            continue
        for number, has_reason in _suppressions(path, text):
            seen += 1
            if not has_reason:
                found.append(f"{path.relative_to(ROOT)}:{number}")

    # Every tracked file under the four trees, and the suppressions in them: a sweep that
    # matched nothing would pass. 121 when written, the sum of a `git grep -o` count of each form.
    assert len(files) > 100
    assert seen >= 100
    assert found == []


def _test_file_for(script: Path) -> Path:
    """`scripts/<category>/foo-bar.sh` -> `tests/scripts/<category>/test_foo_bar.bats`; a `.py`
    script's tests are `test_foo_bar.py`."""
    stem = script.stem.replace("-", "_")
    suffix = ".bats" if script.suffix == ".sh" else ".py"
    return ROOT / "tests" / "scripts" / script.parent.name / f"test_{stem}{suffix}"


def _tests_beyond_help(test_file: Path) -> list[str]:
    """The names of the tests in `test_file` that are not about --help."""
    text = test_file.read_text(encoding="utf-8")
    if test_file.suffix == ".bats":
        names = re.findall(r'^@test\s+"(.*)"\s*\{', text, re.MULTILINE)
    else:
        names = re.findall(r"^def (test_\w+)\(", text, re.MULTILINE)
    return [name for name in names if "help" not in name.lower()]


def _scripts_without_tests(scripts: list[Path]) -> list[str]:
    """Each of `scripts` with no test file under tests/scripts/, or one testing only --help."""
    found: list[str] = []
    for script in scripts:
        test_file = _test_file_for(script)
        shown = script.relative_to(ROOT) if script.is_relative_to(ROOT) else script
        if not test_file.is_file():
            found.append(f"{shown}: no {test_file.relative_to(ROOT)}")
        elif not _tests_beyond_help(test_file):
            found.append(f"{shown}: only --help is tested")
    return found


def test_every_script_has_a_test_file_that_runs_more_than_its_help() -> None:
    scripts = [p for p in _tracked("scripts") if p.suffix in {".sh", ".py"}]

    # Fifty scripts, thirty-one in bash and nineteen in Python, when this was written.
    assert len(scripts) >= 50
    assert _scripts_without_tests(scripts) == []


def test_the_test_rules_hold_a_held_script_as_they_hold_a_released_one(tmp_path: Path) -> None:
    # A held script is in the repository until it passes review, and its tests run in CI as any
    # other's: the rules above select scripts by path, never by status, and a held one without
    # tests is found like any other.
    tracked = {p for p in _tracked("scripts") if p.suffix in {".sh", ".py"}}
    assert tracked == {script.path for script in scripts(ROOT)}
    held = repository_with_a_held_script(tmp_path) / "scripts" / "git" / "wip.sh"
    assert _scripts_without_tests([held]) == [f"{held}: no tests/scripts/git/test_wip.bats"]


def _reads_a_status(text: str) -> bool:
    return (
        bool(re.search(r"\bheld\b", text, re.IGNORECASE))
        or "Held-Reason" in text
        or ("Status: " in text)
    )


def test_the_status_sweep_finds_a_selection_by_status() -> None:
    assert _reads_a_status("bats $(grep -L 'Status: held' tests)")
    assert _reads_a_status("-k 'not Held'")
    assert not _reads_a_status("permissions:\n  statuses: read\n")


def test_no_test_selection_reads_a_scripts_status() -> None:
    # Where CI, make and the runners choose what runs: none of them may skip a held script.
    places = [
        *_tracked(".github"),
        ROOT / "Makefile",
        ROOT / "tests" / "conftest.py",
        ROOT / "tests" / "_helpers.bash",
    ]
    pytest_options = str(
        tomllib.loads((ROOT / "pyproject.toml").read_text(encoding="utf-8"))["tool"]["pytest"]
    )
    found = [
        str(place.relative_to(ROOT))
        for place in places
        if _reads_a_status(place.read_text(encoding="utf-8"))
    ]
    assert len(places) > 10
    assert found == []
    assert not _reads_a_status(pytest_options)


def test_a_test_file_with_only_help_tests_is_found(tmp_path: Path) -> None:
    only_help = tmp_path / "test_x.bats"
    only_help.write_text('@test "x: --help mentions flags" {\n  run x --help\n}\n', "utf-8")
    more = tmp_path / "test_y.py"
    more.write_text("def test_help_exits_zero() -> None: ...\ndef test_y_runs() -> None: ...\n")
    assert _tests_beyond_help(only_help) == []
    assert _tests_beyond_help(more) == ["test_y_runs"]


def test_a_hung_test_fails_instead_of_hanging_the_run(tmp_path: Path) -> None:
    # pyproject's `timeout` applies to every test; a one-second limit stands in for it here.
    (tmp_path / "test_hangs.py").write_text(
        "import time\n\n\ndef test_hangs() -> None:\n    time.sleep(60)\n", encoding="utf-8"
    )
    done = subprocess.run(  # noqa: S603 - fixed argv
        [sys.executable, "-m", "pytest", "-p", "no:cacheprovider", "-o", "timeout=1", "-q"],
        cwd=tmp_path,
        capture_output=True,
        text=True,
        check=False,
        timeout=50,
    )
    assert done.returncode == 1, done.stdout
    assert "Timeout" in done.stdout


def test_pytest_gives_every_test_a_limit() -> None:
    options = tomllib.loads((ROOT / "pyproject.toml").read_text(encoding="utf-8"))
    assert options["tool"]["pytest"]["ini_options"]["timeout"] > 0


# Every shell script runs here, so the bash on PATH must meet lib/bash's floor; under macOS's
# /bin/bash 3.2 each one stops with the floor's message, which is what portable.sh is for.
@pytest.mark.requires("bash")
def test_a_shell_script_finds_its_library_with_no_command_on_path(tmp_path: Path) -> None:
    # A prologue that runs dirname or basename before the library loads ends, with coreutils
    # missing, with status 127 and "command not found" instead of reaching the library.
    # Parameter expansion needs no command: --version runs on bash builtins alone.
    shutil_bash = shutil.which("bash")
    assert shutil_bash is not None
    (tmp_path / "bash").symlink_to(shutil_bash)
    scripts = _shell_scripts()
    found: list[str] = []
    for script in scripts:
        done = subprocess.run(  # noqa: S603 - fixed argv
            [shutil_bash, str(script), "--version"],
            capture_output=True,
            text=True,
            check=False,
            env={"PATH": str(tmp_path), "HOME": str(tmp_path)},
        )
        if done.returncode != 0 or "not found" in done.stderr:
            found.append(f"{script.relative_to(ROOT)}: exit {done.returncode}: {done.stderr}")

    assert len(scripts) >= 31
    assert found == []


def test_the_shell_tools_in_bin_run_no_command_before_the_library_loads() -> None:
    # bin/install.sh and bin/new-script take no --version to run as above; their prologue, up
    # to the first library load, holds no dirname or basename.
    for tool in ("install.sh", "new-script"):
        text = (ROOT / "bin" / tool).read_text(encoding="utf-8")
        prologue = text.split('. "$LIB_BASH/', 1)[0]
        assert re.search(r"\b(?:dirname|basename)\b", prologue) is None, tool


# The names are built from parts, so this file does not hold the forms it looks for.
_SKIPPING_FORMS = (
    "pytest.mark." + "xfail",
    "pytest." + "xfail(",
    "import" + "orskip",
)


def _skipping_forms_in(paths: list[Path]) -> list[str]:
    return [
        f"{path.relative_to(ROOT) if path.is_relative_to(ROOT) else path}:{number}: {form}"
        for path in paths
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1)
        for form in _SKIPPING_FORMS
        if form in line
    ]


def test_no_test_is_expected_to_fail_or_skipped_for_a_missing_module() -> None:
    # An expected failure checks nothing, and skipping on a failed import is a skip for want of a
    # module:
    # neither is one of the reasons .github/scripts/check-skips.sh allows.
    files = [path for path in _tracked("tests") if path.suffix == ".py"]
    assert len(files) > 40
    assert _skipping_forms_in(files) == []


def test_the_skipping_forms_sweep_finds_each_form(tmp_path: Path) -> None:
    sample = tmp_path / "test_sample.py"
    sample.write_text("\n".join(f"x = {form!r}" for form in _SKIPPING_FORMS) + "\n", "utf-8")
    assert len(_skipping_forms_in([sample])) == len(_SKIPPING_FORMS)


def _bats_bodies(text: str) -> dict[str, str]:
    """Each `@test` of a bats file, by name, with its body (up to the `}` closing it)."""
    found: dict[str, str] = {}
    for match in re.finditer(r'^@test\s+"([^\n]*)"\s*\{\n(.*?)^\}', text, re.MULTILINE | re.DOTALL):
        found[match.group(1)] = match.group(2)
    return found


def _bats_helpers(text: str) -> dict[str, str]:
    """Each function a bats file defines, by name, with its body: one line or several."""
    found: dict[str, str] = {}
    for match in re.finditer(
        r"^(\w+)\(\)\s*\{([^\n]*\}|.*?^\})\s*$", text, re.MULTILINE | re.DOTALL
    ):
        found[match.group(1)] = match.group(2)
    return found


def _python_bodies(text: str) -> dict[str, str]:
    """Each top-level function of a Python file, by name, with its body."""
    tree = ast.parse(text)
    return {
        node.name: ast.get_source_segment(text, node) or ""
        for node in tree.body
        if isinstance(node, ast.FunctionDef)
    }


# A test runs the script when its body names it, or calls a helper of the same file that does.
_BATS_RUNS = re.compile(r"\$SCRIPT\b|\$\{SCRIPT\}|\brun\b")
_BATS_STATUS = re.compile(r"\$status|\$\{status\}")
_PY_RUNS = re.compile(r"\brun_script\(|\bSCRIPT_PATH\b|\bSCRIPT\b")
_PY_STATUS = re.compile(r"\breturncode\b|\brc\b|\bstatus\b|\bexit_code\b")


def _tests_that_run_the_script(test_file: Path) -> list[str]:
    """The tests of `test_file` whose bodies run the script and assert on its exit status.

    Mechanical: a body that runs the script (bats: `run`, or `$SCRIPT`; Python: `run_script(`,
    `SCRIPT_PATH`, or a helper of the same file that does either) and reads its status
    (bats: `$status`; Python: `returncode`, `rc`, `status`, `exit_code`). Whether the
    assertions are the right ones is for review.
    """
    text = test_file.read_text(encoding="utf-8")
    if test_file.suffix == ".bats":
        helpers = {name for name, body in _bats_helpers(text).items() if _BATS_RUNS.search(body)}
        runs = _BATS_RUNS
        if helpers:
            runs = re.compile(_BATS_RUNS.pattern + "|" + "|".join(rf"\b{h}\b" for h in helpers))
        return [
            name
            for name, body in _bats_bodies(text).items()
            if runs.search(body) and _BATS_STATUS.search(body)
        ]
    bodies = _python_bodies(text)
    helpers = {
        name
        for name, body in bodies.items()
        if not name.startswith("test_") and _PY_RUNS.search(body)
    }
    runs = _PY_RUNS
    if helpers:
        runs = re.compile(_PY_RUNS.pattern + "|" + "|".join(rf"\b{h}\(" for h in helpers))
    return [
        name
        for name, body in bodies.items()
        if name.startswith("test_") and runs.search(body) and _PY_STATUS.search(body)
    ]


def test_every_script_has_three_tests_that_run_it_and_read_its_status() -> None:
    scripts = [p for p in _tracked("scripts") if p.suffix in {".sh", ".py"}]
    found: list[str] = []
    for script in scripts:
        test_file = _test_file_for(script)
        if not test_file.is_file():
            continue
        running = _tests_that_run_the_script(test_file)
        if len(running) < 3:
            found.append(f"{script.relative_to(ROOT)}: {len(running)} {running}")

    assert len(scripts) >= 50
    assert found == []


def test_the_run_and_status_check_counts_only_tests_that_do_both(tmp_path: Path) -> None:
    bats = tmp_path / "test_x.bats"
    bats.write_text(
        'go() { run "$SCRIPT" "$@"; }\n'
        '@test "runs and reads" {\n  run "$SCRIPT"\n  [ "$status" -eq 0 ]\n}\n'
        '@test "through a helper" {\n  go -n\n  [ "$status" -eq 2 ]\n}\n'
        '@test "true" {\n  true\n}\n'
        '@test "runs, reads nothing" {\n  run "$SCRIPT"\n}\n',
        encoding="utf-8",
    )
    python = tmp_path / "test_y.py"
    python.write_text(
        "def _go():\n    return run_script(SCRIPT_PATH)\n\n\n"
        "def test_a():\n    assert _go().returncode == 0\n\n\n"
        "def test_b():\n    assert True\n",
        encoding="utf-8",
    )
    assert _tests_that_run_the_script(bats) == ["runs and reads", "through a helper"]
    assert _tests_that_run_the_script(python) == ["test_a"]


# A test with no assertion passes whatever the code does. Neither linter has a rule for it:
# ruff's flake8-pytest-style rules (PT001 to PT031) judge how pytest is used, not whether a test
# asserts, and pylint has none either. So the check is this one: a pytest test holds an `assert`
# or a `pytest.raises`/`pytest.fail`; a bats test holds a `[ ]` or `[[ ]]` test, an `assert_`
# helper, or a command whose failure fails it (bats: "a test fails if any command returns a
# non-zero status").
_PY_ASSERTS = re.compile(r"\bassert\b|\bpytest\.(?:raises|fail|warns)\b")
_BATS_ASSERTS = re.compile(
    r"(?:^|\s)\[\[? |\bassert_\w+|^\s*(?:grep|cmp|diff|test)\b|\breturn 1\b|\bfalse\b",
    re.MULTILINE,
)


def _tests_without_an_assertion(test_file: Path) -> list[str]:
    text = test_file.read_text(encoding="utf-8")
    if test_file.suffix == ".bats":
        helpers = {name for name, body in _bats_helpers(text).items() if _BATS_ASSERTS.search(body)}
        asserts = _BATS_ASSERTS
        if helpers:
            asserts = re.compile(
                _BATS_ASSERTS.pattern + "|" + "|".join(rf"\b{h}\b" for h in helpers), re.MULTILINE
            )
        return [name for name, body in _bats_bodies(text).items() if not asserts.search(body)]
    bodies = _python_bodies(text)
    helpers = {n for n, b in bodies.items() if not n.startswith("test_") and _PY_ASSERTS.search(b)}
    asserts = _PY_ASSERTS
    if helpers:
        asserts = re.compile(_PY_ASSERTS.pattern + "|" + "|".join(rf"\b{h}\(" for h in helpers))
    return [n for n, b in bodies.items() if n.startswith("test_") and not asserts.search(b)]


def test_every_test_asserts_something() -> None:
    files = [p for p in _tracked("tests") if p.suffix == ".bats" or p.name.startswith("test_")]
    found = [
        f"{path.relative_to(ROOT)}: {name}"
        for path in files
        for name in _tests_without_an_assertion(path)
    ]
    assert len(files) > 80
    assert found == []


def test_the_assertion_check_finds_a_test_without_one(tmp_path: Path) -> None:
    bats = tmp_path / "test_x.bats"
    bats.write_text(
        'check() { [ "$1" = ok ]; }\n'
        '@test "asserts" {\n  run true\n  [ "$status" -eq 0 ]\n}\n'
        '@test "through a helper" {\n  check ok\n}\n'
        '@test "asserts nothing" {\n  run true\n}\n',
        encoding="utf-8",
    )
    python = tmp_path / "test_y.py"
    python.write_text(
        "def _check(x):\n    assert x\n\n\n"
        "def test_a():\n    _check(1)\n\n\n"
        "def test_b():\n    run()\n",
        encoding="utf-8",
    )
    assert _tests_without_an_assertion(bats) == ["asserts nothing"]
    assert _tests_without_an_assertion(python) == ["test_b"]


def _keeps_the_rest_from_its_first_operand(text: str) -> bool:
    """Whether a script's parser keeps its first operand and every word after it as one list.

    That list is a command line the script runs (strace-summary.sh's `CMD=("$@")` in its `*)`
    arm): a universal flag inside it is the command's, so the script must declare
    `args_stop_at_first_operand`. A `--)` arm that does the same needs no declaration: no flag
    is read after `--` in any script.
    """
    lines = text.splitlines()
    for number, line in enumerate(lines):
        if not re.match(r"\s*\*\)", line):
            continue
        arm: list[str] = []
        for following in [line, *lines[number + 1 :]]:
            arm.append(following)
            if following.rstrip().endswith(";;"):
                break
        if re.search(r'\w+=\("\$@"\)', "\n".join(arm)):
            return True
    return False


def _declares_stop_at_first_operand(text: str) -> bool:
    return re.search(r"^args_stop_at_first_operand$", text, re.MULTILINE) is not None


def test_every_command_wrapper_and_only_one_stops_at_its_first_operand() -> None:
    # docs/style.md, "Universal CLI flags": a universal flag is read anywhere before `--`, except
    # in a script whose operands are a command line to run, which declares it.
    scripts = _shell_scripts()
    found: list[str] = []
    wrappers = 0
    for path in scripts:
        text = path.read_text(encoding="utf-8")
        keeps = _keeps_the_rest_from_its_first_operand(text)
        wrappers += keeps
        if keeps != _declares_stop_at_first_operand(text):
            found.append(
                f"{path.relative_to(ROOT)}: keeps its operands as a command line: {keeps}, "
                f"declares args_stop_at_first_operand: {not keeps}"
            )

    assert len(scripts) >= 30
    # strace-summary.sh, when this was written: the extractor is not finding nothing.
    assert wrappers >= 1
    assert found == []


def test_the_stop_at_first_operand_check_tells_a_wrapper_from_an_operand_reader() -> None:
    wrapper = '    case "$1" in\n      *)\n        CMD=("$@")\n        return 0\n        ;;\n'
    one_line = '      *) CMD=("$@"); return 0 ;;\n'
    after_dashes = '      --)\n        shift\n        TARGET_CMD=("$@")\n        ;;\n'
    reader = '      *)\n        set_target "$1"\n        shift\n        ;;\n      --) X=("$@") ;;\n'
    assert _keeps_the_rest_from_its_first_operand(wrapper)
    assert _keeps_the_rest_from_its_first_operand(one_line)
    assert not _keeps_the_rest_from_its_first_operand(after_dashes)
    assert not _keeps_the_rest_from_its_first_operand(reader)
    assert _declares_stop_at_first_operand("args_value_options --x\nargs_stop_at_first_operand\n")
    assert not _declares_stop_at_first_operand("# args_stop_at_first_operand\n")


# A BSD utility reads its options with getopt(3), which stops "up to the first non-option
# argument" and does not permute (macOS getopt(3)), so a `--` after an operand is an operand
# itself: macOS chmod reads `chmod +x -- FILE` as a chmod of a file named "--". `--` is portable
# only before the first operand. chmod, chown and chgrp take a mode or an owner first; a path
# after it that could begin with "-" goes through path_operand instead.
_DASHES_AFTER_AN_OPERAND = re.compile(
    r"(?:^|[\s;&|(])(?:chmod|chown|chgrp)(?:\s+-[A-Za-z]+)*\s+[^-\s]\S*\s+--(?:\s|$)"
)


def _dashes_after_an_operand(path: Path) -> list[str]:
    return [
        f"{path.relative_to(ROOT) if path.is_relative_to(ROOT) else path}:{number}"
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1)
        if not line.lstrip().startswith("#") and _DASHES_AFTER_AN_OPERAND.search(line)
    ]


def test_no_shell_code_puts_dashes_after_a_mode_or_an_owner() -> None:
    files = [
        p
        for p in _tracked("scripts", "lib", "bin")
        if p.suffix == ".sh" or (p.parent.name == "bin" and not p.suffix)
    ]
    chmods = sum(
        len(re.findall(r"\bchmod\b", p.read_text(encoding="utf-8"))) for p in files if p.is_file()
    )
    found = [entry for path in files if path.is_file() for entry in _dashes_after_an_operand(path)]
    assert len(files) > 40
    # The sweep reads the files that run chmod: a dozen or more, when this was written.
    assert chmods >= 5
    assert found == []


def test_the_dashes_sweep_finds_them_after_a_mode_and_not_before_it(tmp_path: Path) -> None:
    sample = tmp_path / "x.sh"
    sample.write_text(
        'chmod +x -- "$f"\n'
        '  chmod -R 0644 -- "$d"\n'
        'chown root:root -- "$f"\n'
        'chmod -- "$mode" "$f"\n'
        'chmod +x "$f"\n'
        'rm -f -- "$f"\n'
        '# chmod +x -- "$f" in a comment\n',
        encoding="utf-8",
    )
    assert [e.rsplit(":", 1)[1] for e in _dashes_after_an_operand(sample)] == ["1", "2", "3"]


def test_the_value_option_check_sees_a_one_line_arm() -> None:
    text = (
        "args_value_options --aa\n"
        '    case "$1" in\n'
        "      --aa)\n"
        '        require_value "$@"\n'
        "        ;;\n"
        '      --zz | -z) require_value "$@"; ZZ="$2"; shift 2 ;;\n'
    )
    assert _value_taking_arms(text) == {"--aa", "--zz", "-z"}
    assert _declared_value_options(text) == {"--aa"}


# Code built at run time and handed to a shell or an interpreter: `eval`, `bash -c` or `sh -c`
# given anything but a single-quoted literal, `source` or `.` of a path that is not a literal, and
# in Python `shell=True`, `os.system`, `eval(` and `exec(`. Each kind found must be on this list
# with the reason it is safe, so a new one is argued in review rather than slipping in.
_DYNAMIC_SHELL = re.compile(
    r"(?:^|[;&|(]\s*|\b(?:then|do|else)\s+)eval\b"
    r"|(?:\bbash|\bsh|\$\{?BASH\}?\"?)\s+-c\s+(?!')"
    r"|^\s*(?:source|\.)\s+(?![\"']?[\w./-]+[\"']?\s*(?:#.*)?$)",
    re.MULTILINE,
)
_DYNAMIC_PYTHON = re.compile(r"\bshell=True\b|\bos\.system\(|(?<![\w.])eval\(|(?<![\w.])exec\(")
DYNAMIC_CODE_ALLOWED: dict[str, str] = {
    # Every script loads the library from the directory it found, a path it built itself from
    # its own location or UTILIFEX_LIB_BASH; the file names are literals.
    r'^\s*\. "\\?\$LIB_BASH/[a-z]+\.sh"$': "the library load, a literal name under LIB_BASH",
    r'^\s*\. "\$\{BASH_SOURCE\[0\]%/\*\}/[a-z]+\.sh"$': "a library file loading its sibling",
}


def _dynamic_code(path: Path) -> list[str]:
    """Each line of `path` that builds code at run time and is not on the allowed list."""
    text = path.read_text(encoding="utf-8")
    pattern = _DYNAMIC_PYTHON if _is_python(path, text) else _DYNAMIC_SHELL
    found: list[str] = []
    for number, line in enumerate(text.splitlines(), 1):
        code = line.split(" #", 1)[0] if not line.lstrip().startswith("#") else ""
        if not pattern.search(code):
            continue
        if any(re.search(pattern, code) for pattern in DYNAMIC_CODE_ALLOWED):
            continue
        found.append(f"{path.relative_to(ROOT) if path.is_relative_to(ROOT) else path}:{number}")
    return found


def test_no_code_is_built_at_run_time_but_the_allowed_kinds() -> None:
    files = [
        p
        for p in _tracked("scripts", "lib", "bin", "src")
        if p.suffix in {".sh", ".py"} or p.parent.name == "bin"
    ]
    found = [entry for path in files if path.is_file() for entry in _dynamic_code(path)]
    assert len(files) > 80
    assert found == []


def test_the_dynamic_code_sweep_finds_each_kind(tmp_path: Path) -> None:
    sample = tmp_path / "x.sh"
    sample.write_text(
        'eval "$line"\n'
        'bash -c "$cmd"\n'
        'sh -c "$cmd"\n'
        '"$BASH" -c "$cmd"\n'
        'source "$config"\n'
        '. "$LIB_BASH/log.sh"\n'
        "bash -c 'exit 0' _ \"$x\"\n"
        "yq eval true f\n",
        encoding="utf-8",
    )
    python = tmp_path / "y.py"
    python.write_text("subprocess.run(x, shell=True)\nos.system(x)\neval(x)\n", "utf-8")
    assert [e.rsplit(":", 1)[1] for e in _dynamic_code(sample)] == ["1", "2", "3", "4", "5"]
    assert len(_dynamic_code(python)) == 3


# Prose is written in the third person or the imperative (docs/style.md, "Markdown"): no
# first-person pronoun outside code. Markdown is read outside fenced blocks and inline code;
# other files only in their `#` comments. Each allowed line is a real quotation, named here.
_FIRST_PERSON = re.compile(
    r"(?i:\b(?:we|our|ours|ourselves|us|my)\b|\bwe'(?:re|ve|ll|d)\b)"
    r"|(?<![\w./(?-])I(?![\w/.)-])|\bI'(?:m|ve|ll|d)\b"
)
FIRST_PERSON_ALLOWED: dict[str, str] = {
    # The code of conduct the organisation's repositories share, kept in their common wording.
    "CODE_OF_CONDUCT.md": "",
    # A quotation of the requests library's source, named as such.
    "tests/scripts/docker/test_registry_cleanup.py": "When being redirected we may want",
    # git's conflict marker for the current side, quoted from git-merge-tree output.
    "scripts/git/safe-rebase-onto-main.sh": ".our",
    # An example bucket name and a path in a test fixture, not prose.
    "scripts/backup/preflight.sh": "s3:my-bucket",
    "tests/scripts/automation/test_deploy_preflight.bats": "/mnt/my disk",
}


def _prose(path: Path, text: str) -> list[tuple[int, str]]:
    """The lines of `text` that are prose, with their numbers, code taken out."""
    found: list[tuple[int, str]] = []
    markdown = path.suffix == ".md"
    fenced = False
    for number, line in enumerate(text.splitlines(), 1):
        if markdown:
            if line.lstrip().startswith(("```", "~~~")):
                fenced = not fenced
                continue
            if not fenced:
                found.append((number, re.sub(r"`[^`]*`", "", line)))
            continue
        comment = re.search(r"(?:^|\s)#\s(.*)$", line)
        if comment is not None:
            found.append((number, comment.group(1)))
    return found


def _first_person(path: Path, text: str) -> list[int]:
    allowed = FIRST_PERSON_ALLOWED.get(
        path.relative_to(ROOT).as_posix() if path.is_relative_to(ROOT) else ""
    )
    return [
        number
        for number, prose in _prose(path, text)
        if _FIRST_PERSON.search(prose) and (allowed is None or (allowed and allowed not in prose))
    ]


def test_no_prose_is_written_in_the_first_person() -> None:
    files = [p for p in _tracked_text_files() if p.name != "CHANGELOG.md"]
    found = [
        f"{path.relative_to(ROOT)}:{number}"
        for path in files
        for number in _first_person(path, path.read_text(encoding="utf-8"))
    ]
    assert len(files) > 200
    assert found == []


def test_the_first_person_sweep_finds_each_form(tmp_path: Path) -> None:
    sample = tmp_path / "x.md"
    sample.write_text(
        "We wrote it.\nOur script.\nLet us see.\nI ran it.\nmy disk\n"
        "It reads I/O, an -I flag and API keys.\n`we` in code\n```\nwe in a block\n```\n",
        encoding="utf-8",
    )
    script = tmp_path / "x.sh"
    script.write_text("# we check it\necho we  # not a comment word: code\n", encoding="utf-8")
    assert _first_person(sample, sample.read_text(encoding="utf-8")) == [1, 2, 3, 4, 5]
    assert _first_person(script, script.read_text(encoding="utf-8")) == [1]


# The scripts held from release, each for one of the three faults the bar in
# docs/development/contributing.md ("From held to released") names. This list is the reviewed
# decision: a status cannot change in a header without the change here, in the same pull request.
HELD_SCRIPTS = frozenset(
    {
        "scripts/automation/cron-doctor.sh",
        "scripts/automation/deploy-preflight.sh",
        "scripts/backup/offsite-sync.sh",
        "scripts/backup/preflight.sh",
        "scripts/backup/snapshot.sh",
        "scripts/database/migration-safety-checker.py",
        "scripts/docker/compose-lint.sh",
        "scripts/docker/image-size-auditor.py",
        "scripts/git/safe-rebase-onto-main.sh",
        "scripts/git/signed-commit-verifier.sh",
        "scripts/networking/firewall-auditor.sh",
        "scripts/networking/wireguard-peer-gen.py",
        "scripts/security/cert-expiry-monitor.sh",
        "scripts/text-processing/config-validator.sh",
        "scripts/text-processing/json-flatten.py",
    }
)


def test_the_held_scripts_are_the_reviewed_list_each_with_its_reason() -> None:
    found = {script.path.relative_to(ROOT).as_posix(): script for script in scripts(ROOT)}
    held = {path for path, script in found.items() if script.is_held}

    # Fifty scripts when this was written; a sweep over nothing would pass.
    assert len(found) >= 50
    assert held == HELD_SCRIPTS
    for path in sorted(HELD_SCRIPTS):
        assert found[path].status == "held", path
        assert found[path].held_reason.strip(), path
    assert {script.status for path, script in found.items() if path not in held} == {"released"}


_NUMBER_WORDS = [
    *("zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten"),
    *("eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen"),
    *("eighteen", "nineteen"),
]
_TENS = ["", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"]


def _in_words(number: int) -> str:
    """A number below a hundred as the README writes it at the start of a sentence."""
    if number < len(_NUMBER_WORDS):
        word = _NUMBER_WORDS[number]
    else:
        tens, units = divmod(number, 10)
        word = _TENS[tens] + (f"-{_NUMBER_WORDS[units]}" if units else "")
    return word.capitalize()


def test_the_readme_counts_the_scripts_their_headers_give() -> None:
    # README.md counts the scripts, the categories, each language and each release status; which
    # scripts are held is left to the generated per-category indices, which cannot go stale.
    found = scripts(ROOT)
    shell = sum(script.path.suffix == ".sh" for script in found)
    held = sum(script.is_held for script in found)
    readme = (ROOT / "README.md").read_text(encoding="utf-8")
    first_screen = readme[: readme.index("\n## ", readme.index("\n## ") + 1)]
    categories = len({script.category for script in found})

    assert len(found) >= 50
    assert (
        f"{_in_words(len(found))} scripts in {_in_words(categories).lower()} categories" in readme
    )
    released = _in_words(len(found) - held).lower()
    released_and_held = f"{released} are released and {_in_words(held).lower()} are held"
    assert released_and_held in " ".join(first_screen.split())
    assert f"The {shell} shell scripts" in readme
    assert f"The {len(found) - shell} Python scripts" in readme
    assert "docs/per-category" in readme
    assert "--status held" in readme


# README.md is the package's long description on PyPI (`readme` in pyproject.toml), where a link
# or an image resolves against nothing: every target it names is an absolute https URL. A
# fragment alone ("#install") fails too, since PyPI's renderer gives headings no ids.
# "](" opens every inline target, the outer one of a badge (an image inside a link) included.
_MARKDOWN_TARGET = re.compile(r"\]\(\s*<?([^)\s>]+)")
_REFERENCE_TARGET = re.compile(r"^\s{0,3}\[[^\]]+\]:\s*<?(\S+?)>?(?:\s|$)", re.MULTILINE)
_HTML_TARGET = re.compile(r"""\b(?:href|src)\s*=\s*["']([^"']+)["']""", re.IGNORECASE)


def _link_targets(text: str) -> list[str]:
    """Every link and image target in Markdown `text`, fenced code and inline code taken out."""
    lines: list[str] = []
    fenced = False
    for line in text.splitlines():
        if line.lstrip().startswith(("```", "~~~")):
            fenced = not fenced
        elif not fenced:
            lines.append(re.sub(r"`[^`]*`", "", line))
    prose = "\n".join(lines)
    return [
        match.group(1)
        for pattern in (_MARKDOWN_TARGET, _REFERENCE_TARGET, _HTML_TARGET)
        for match in pattern.finditer(prose)
    ]


def _relative_targets(text: str) -> list[str]:
    return [target for target in _link_targets(text) if not target.startswith("https://")]


def test_every_link_in_the_readme_is_an_absolute_url() -> None:
    targets = _link_targets((ROOT / "README.md").read_text(encoding="utf-8"))

    # Over twenty links when this was written: a sweep that found none would pass.
    assert len(targets) >= 20
    assert [target for target in targets if not target.startswith("https://")] == []


def test_the_link_sweep_finds_each_relative_form() -> None:
    sample = (
        "[doc](docs/index.md) and ![logo](img/logo.png) and [up](#install)\n"
        "[ok](https://example.org/a) `[code](not/a/link)`\n"
        "[![badge](https://example.org/b.svg)](.github/workflows/ci.yml)\n"
        '<img src="img/b.png"> <a href="https://example.org/b">b</a>\n'
        "```\n[fenced](not/a/link)\n```\n"
        "[ref]: docs/ref.md\n"
    )

    assert _relative_targets(sample) == [
        "docs/index.md",
        "img/logo.png",
        "#install",
        ".github/workflows/ci.yml",
        "docs/ref.md",
        "img/b.png",
    ]
    assert len(_link_targets(sample)) == 9


# A held script (docs/style.md, "Required header": `Status: held`) is never presented as
# available: wherever a page names it, the same paragraph says "held", as the marker "(held)"
# after its name does (docs/style.md, "Release status"). A paragraph here is a run of lines
# between blank lines, except that each list item and each table row is one on its own and a
# fenced code block is one whole. The pages are every tracked Markdown file but CHANGELOG.md,
# which records what was.
_HELD_WORD = re.compile(r"\bheld\b", re.IGNORECASE)


def _paragraphs(text: str) -> list[str]:
    found: list[str] = []
    current: list[str] = []
    fenced = False
    for line in [*text.splitlines(), ""]:
        if line.lstrip().startswith(("```", "~~~")):
            current.append(line)
            if fenced:
                found.append("\n".join(current))
                current = []
            fenced = not fenced
            continue
        if fenced:
            current.append(line)
            continue
        if re.match(r"\s*(?:[-*+]|\d+[.)])\s|\s*\|", line) or not line.strip():
            if current:
                found.append("\n".join(current))
            current = [line] if line.strip() else []
            continue
        current.append(line)
    return found


def _script_names(script: Path) -> re.Pattern[str]:
    """The ways a page names a script: its file name, its installed command, or, where the name
    holds a hyphen and so names nothing but the script, its file name without the extension."""
    stem, category = re.escape(script.stem), re.escape(script.parent.name)
    bare = rf"|(?<![\w./-]){stem}(?![\w.-])" if "-" in script.stem else ""
    return re.compile(
        rf"(?<![\w.-])(?:{stem}\.(?:sh|py)|utilifex-{category}-{stem})(?![\w-]){bare}"
    )


_COMMENT_MARKER = re.compile(r"^[ \t]*#[ \t]?", re.MULTILINE)


def _page_text(page: Path) -> str:
    """A page as a reader sees it: outside Markdown a comment marker starts a line, so a lone
    "#" is a blank line and a script's header splits into its paragraphs."""
    text = page.read_text(encoding="utf-8")
    return text if page.suffix == ".md" else _COMMENT_MARKER.sub("", text)


def _unmarked_mentions(root: Path, pages: list[Path]) -> tuple[int, list[str]]:
    """Every mention of a script in `pages`, counted, and those of a held one without "held".

    A script's own file is not read for itself: its --help starts with "HELD, not yet released".
    """
    named = [(script, _script_names(script.path)) for script in scripts(root)]
    mentions = 0
    found: list[str] = []
    for page in pages:
        for paragraph in _paragraphs(_page_text(page)):
            for script, names in named:
                if page == script.path or not names.search(paragraph):
                    continue
                mentions += 1
                if script.is_held and not _HELD_WORD.search(paragraph):
                    first = paragraph.strip().splitlines()[0]
                    found.append(f"{page.relative_to(root)}: {script.path.name}: {first}")
    return mentions, found


#: Where else a reader is offered a script as available: the issue and pull-request templates,
#: the --help text and header examples of every script (of the others: its own file is not read
#: for itself) and of the bin/ tools, the mkdocs nav and the Makefile's help.
_OFFERING_FILES = (
    ".github/ISSUE_TEMPLATE/*",
    ".github/PULL_REQUEST_TEMPLATE*",
    "scripts/*/*.sh",
    "scripts/*/*.py",
    "bin/*",
    "mkdocs.yml",
    "Makefile",
)


#: A command that runs the installer: `bin/install.sh`, or a path ending in it, then its options.
_INSTALL_STEP = re.compile(r"(?:^|[\s\"'`/])bin/install\.sh[\"']?(?:\s|$)")


def _install_steps(page: Path) -> list[str]:
    """The installer commands in `page`'s fenced code blocks and its inline code spans."""
    steps: list[str] = []
    for paragraph in _paragraphs(page.read_text(encoding="utf-8")):
        fenced = paragraph.lstrip().startswith(("```", "~~~"))
        pieces = paragraph.splitlines() if fenced else re.findall(r"`([^`]+)`", paragraph)
        steps += [piece.strip() for piece in pieces if _INSTALL_STEP.search(piece)]
    return steps


def test_a_recipe_that_uses_held_scripts_installs_them() -> None:
    # A recipe that names a held script says so at its top ("**Uses held scripts.**"); its install
    # step then passes --include-held, or the steps after it stop at "command not found".
    recipes = [
        page
        for page in _tracked("*.md")
        if "recipes/" in page.as_posix() and "**Uses held scripts.**" in page.read_text("utf-8")
    ]
    steps = [(page, step) for page in recipes for step in _install_steps(page)]
    found = [
        f"{page.relative_to(ROOT)}: {step}"
        for page, step in steps
        if step != "bin/install.sh" and "--include-held" not in step
    ]

    # The control: an install step is found, and one without the option is caught.
    assert _INSTALL_STEP.search('"$RUNNER_TEMP/utilifex/bin/install.sh" --only=docker')
    assert not _INSTALL_STEP.search("https://example.org/contrib/install.sh")
    assert len(recipes) >= 20
    assert len(steps) >= 10
    assert found == []


def test_no_page_presents_a_held_script_as_available() -> None:
    markdown = [p for p in _tracked("*.md") if p.name != "CHANGELOG.md"]
    others = [p for p in _tracked(*_OFFERING_FILES) if p.suffix != ".md"]
    mentions, found = _unmarked_mentions(ROOT, markdown)
    other_mentions, other_found = _unmarked_mentions(ROOT, others)

    assert len(markdown) > 80
    # Every file that names any script, released or held, is read: a sweep that matched no
    # mention would pass. Well over a hundred mentions in the Markdown pages when this was
    # written, and the outside floor is likewise set from a count taken before (see below).
    assert mentions >= 100
    assert len(others) >= 60
    # 11 outside Markdown when this was written (each script's 50 of itself are not counted).
    assert other_mentions >= 10
    assert [*found, *other_found] == []


def test_a_held_script_named_without_held_in_its_paragraph_is_found(tmp_path: Path) -> None:
    root = repository_with_a_held_script(tmp_path)
    readme = root / "scripts" / "git" / "README.md"
    readme.write_text(
        "# git\n\n"
        "Run `wip.sh` to tidy up.\n\n"
        "- `utilifex-git-wip --dry-run` lists what it would do.\n"
        "- `wip.sh` (held) is under review.\n\n"
        "| `out.sh` | released |\n"
        "| `wip.sh` | the second row |\n\n"
        "This paragraph says held and names nothing.\n\n"
        "```bash\n# wip.sh is held: not yet released\n./wip.sh\n```\n\n"
        "```bash\n./wip.sh --dry-run\n```\n",
        encoding="utf-8",
    )
    mentions, found = _unmarked_mentions(root, [readme])

    assert mentions == 7
    assert [entry.split(": ", 2)[2] for entry in found] == [
        "Run `wip.sh` to tidy up.",
        "- `utilifex-git-wip --dry-run` lists what it would do.",
        "| `wip.sh` | the second row |",
        "```bash",
    ]


def test_a_held_script_named_bare_is_found_where_the_name_is_unambiguous(tmp_path: Path) -> None:
    # A name with a hyphen, the script's file name without its extension, names that script and
    # nothing else ("weekly cron-doctor sweeps"); a name without one ("snapshot") is a word.
    root = repository_with_a_held_script(tmp_path)
    (root / "scripts" / "git" / "wip.sh").rename(root / "scripts" / "git" / "wip-tool.sh")
    readme = root / "scripts" / "git" / "README.md"
    readme.write_text(
        "# git\n\n"
        "Run wip-tool weekly.\n\n"
        "Then wip-tool (held) again.\n\n"
        "A wip-toolbox, a nowip-tool and docs/wip-tool are other names.\n\n"
        "A wip is a word.\n",
        encoding="utf-8",
    )
    mentions, found = _unmarked_mentions(root, [readme])

    assert mentions == 2
    assert [entry.split(": ", 2)[2] for entry in found] == ["Run wip-tool weekly."]


def test_a_held_script_offered_outside_markdown_is_found(tmp_path: Path) -> None:
    # The other places a reader is offered a script: issue and pull-request templates, another
    # script's --help text and header examples, a bin/ tool, the mkdocs nav and the Makefile's
    # help. A comment marker is read as the start of a line, so a "#" line is a blank one.
    root = repository_with_a_held_script(tmp_path)
    out = root / "scripts" / "git" / "out.sh"
    out.write_text(
        out.read_text(encoding="utf-8")
        + "#\n# Examples:\n#   wip.sh --dry-run\n#\n#   wip.sh (held) once released\n\n"
        + "usage() {\n  cat <<EOF\nSee also: wip.sh for the rest.\nEOF\n}\n",
        encoding="utf-8",
    )
    template = root / ".github" / "ISSUE_TEMPLATE" / "bug.yml"
    template.parent.mkdir(parents=True)
    template.write_text("body:\n  - type: input\n    label: Ran utilifex-git-wip?\n", "utf-8")
    makefile = root / "Makefile"
    makefile.write_text("help:\n\t@echo 'make tidy   runs wip.sh'\n", encoding="utf-8")
    mkdocs = root / "mkdocs.yml"
    mkdocs.write_text("nav:\n  - Tidy: scripts/git/wip.sh.md\n", encoding="utf-8")
    tool = root / "bin" / "find-script"
    tool.parent.mkdir()
    tool.write_text('"""Usage: find-script wip.sh."""\n', encoding="utf-8")
    held = root / "scripts" / "git" / "wip.sh"
    held.write_text(held.read_text(encoding="utf-8") + "# Examples:\n#   wip.sh -n\n", "utf-8")
    pages = [out, template, makefile, mkdocs, tool, held]
    mentions, found = _unmarked_mentions(root, pages)

    # The held script's own file is not counted: its --help says HELD on its first line.
    assert mentions == 7
    assert [entry.split(": ", 2)[0] for entry in found] == [
        "scripts/git/out.sh",
        "scripts/git/out.sh",
        ".github/ISSUE_TEMPLATE/bug.yml",
        "Makefile",
        "mkdocs.yml",
        "bin/find-script",
    ]


# The skip rule .github/scripts/check-skips.sh enforces on the output of a CI run: a test skips
# only for "Linux only" off Linux, or "TOOL IS installed; this test only runs on hosts without
# TOOL". A test that needs a tool requires it (`pytest.mark.requires`, tests/prerequisites.py;
# for bats, tests/setup_suite.bash) and fails without it, naming the remedy. The checker sees a
# skip only where it happens, and every CI runner has the tools, so a skip such as "jq not
# installed" would go unseen on every runner and fire only on a machine without jq. This reads
# every skip's reason in the test sources instead.
_BATS_SKIP = re.compile(r"""(?:^\s*|[;&|{]\s*|\bthen\s+)skip(?:\s+(["'])(.*?)\1)?\s*(?:#.*)?$""")
_PY_SKIP = re.compile(r"""(?:\breason=|\bpytest\.skip\()\s*(?:(["'])(.*?)\1|([A-Z_]+)\b)""")


def _skip_is_allowed(reason: str) -> bool:
    hosts_without = re.fullmatch(
        r"(\S+) IS installed; this test only runs on hosts without (\S+)", reason
    )
    return reason == "Linux only" or (
        hosts_without is not None and hosts_without.group(1) == hosts_without.group(2)
    )


def _skips(path: Path) -> list[tuple[int, str]]:
    """Each skip in `path` with its reason; a reason given as a name reads `<NAME>`."""
    pattern = _BATS_SKIP if path.suffix in {".bats", ".bash"} else _PY_SKIP
    found: list[tuple[int, str]] = []
    for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        if line.lstrip().startswith("#"):
            continue
        match = pattern.search(line)
        if match is None:
            continue
        name = match.group(3) if pattern is _PY_SKIP else None
        found.append((number, f"<{name}>" if name else match.group(2) or ""))
    return found


def _refused(skips: list[tuple[str, int, str]]) -> list[str]:
    """Each skip, as (path in the repository, line, reason), that the skip rule refuses."""
    return [
        f"{path}:{number}: {reason}"
        for path, number, reason in skips
        if not _skip_is_allowed(reason)
    ]


def test_every_skip_in_the_tests_is_one_the_skip_rule_allows() -> None:
    # This file holds each form as data, for the sweep's own test below.
    files = [
        p
        for p in _tracked("tests")
        if p.suffix in {".bats", ".bash", ".py"} and p != Path(__file__).resolve()
    ]
    skips = [
        (path.relative_to(ROOT).as_posix(), number, reason)
        for path in files
        for number, reason in _skips(path)
    ]

    assert len(files) > 80
    # The extractor reads the skips there are: three "Linux only" (tests/_helpers.bash,
    # tests/job/support.py, test_systemd_timer_builder.py) and two hosts-without (borg in
    # test_snapshot.bats, alloy in test_promtail_to_alloy.bats).
    assert len(skips) >= 5
    assert "Linux only" in {reason for _, _, reason in skips}
    assert any("IS installed" in reason for _, _, reason in skips)
    assert _refused(skips) == []


def test_a_skip_for_want_of_bash_or_restic_is_refused() -> None:
    # A skip for a bash below the floor and one for a missing tool, planted in real test files
    # beside an allowed one: each of the two is refused.
    floor = (
        "only runs where bash is 4.3 or later, which lib/bash needs; "
        "make setup-check says how to get it"
    )
    planted = [
        ("tests/lib/test_report_parity.py", 85, floor),
        ("tests/scripts/backup/test_restore_drill.py", 412, "restic not installed"),
        ("tests/job/support.py", 27, "Linux only"),
    ]
    assert _refused(planted) == [
        f"tests/lib/test_report_parity.py:85: {floor}",
        "tests/scripts/backup/test_restore_drill.py:412: restic not installed",
    ]


def test_the_skip_sweep_reads_each_form(tmp_path: Path) -> None:
    bats = tmp_path / "x.bats"
    bats.write_text(
        '  skip "jq not installed"\n'
        '  [[ "$(uname -s)" == Linux ]] || skip "Linux only"\n'
        "  skip\n"
        "  lint --skip-compose\n"
        "  # skip 'in a comment'\n"
        "    skip 'jq IS installed; this test only runs on hosts without jq'\n",
        encoding="utf-8",
    )
    python = tmp_path / "x.py"
    python.write_text(
        '@pytest.mark.skipif(x, reason="restic not installed")\n'
        "pytest.skip(NEEDS_BASH_FLOOR)\n"
        "@pytest.mark.skipif(x, reason=OTHER)\n",
        encoding="utf-8",
    )
    assert _skips(bats) == [
        (1, "jq not installed"),
        (2, "Linux only"),
        (3, ""),
        (6, "jq IS installed; this test only runs on hosts without jq"),
    ]
    assert _skips(python) == [
        (1, "restic not installed"),
        (2, "<NEEDS_BASH_FLOOR>"),
        (3, "<OTHER>"),
    ]
    assert [_skip_is_allowed(reason) for _, reason in _skips(bats)] == [False, True, False, True]
    assert not any(_skip_is_allowed(reason) for _, reason in _skips(python))
