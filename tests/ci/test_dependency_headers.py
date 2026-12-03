"""Every external command a script runs is declared in its header.

`bin/check-deps` and the generated index read `Deps-Required` and `Deps-Optional` and nothing
else (docs/style.md, "Required header"), so a command a script runs but does not declare is one
`check-deps` never reports missing. The commands are found mechanically:

- shell: the names given to `have`, `require` and `command -v`, and the first word of each
  simple command that is not a shell builtin or keyword, a function the script or lib/bash
  defines, or one of the base commands docs/dependencies.md says every system has;
- Python: the first element of each list literal that starts with a command name (an argv),
  and each name given to `shutil.which`, `have` or `require`.

Quoted text, comments, here-documents and arithmetic are not code, so their words are not read
as commands; a `$(...)` inside double quotes is.
"""

from __future__ import annotations

import ast
import re
import subprocess
from pathlib import Path

import pytest

from utilifex.headers import read_script

ROOT = Path(__file__).resolve().parents[2]

#: bash's builtins and reserved words (man bash, SHELL BUILTIN COMMANDS and RESERVED WORDS).
BASH_BUILTINS = frozenset(
    {
        "alias",
        "bg",
        "bind",
        "break",
        "builtin",
        "caller",
        "cd",
        "command",
        "compgen",
        "complete",
        "compopt",
        "continue",
        "declare",
        "dirs",
        "disown",
        "echo",
        "enable",
        "eval",
        "exec",
        "exit",
        "export",
        "false",
        "fc",
        "fg",
        "getopts",
        "hash",
        "help",
        "history",
        "jobs",
        "kill",
        "let",
        "local",
        "logout",
        "mapfile",
        "popd",
        "printf",
        "pushd",
        "pwd",
        "read",
        "readarray",
        "readonly",
        "return",
        "set",
        "shift",
        "shopt",
        "source",
        "suspend",
        "test",
        "times",
        "trap",
        "true",
        "type",
        "typeset",
        "ulimit",
        "umask",
        "unalias",
        "unset",
        "wait",
        "if",
        "then",
        "else",
        "elif",
        "fi",
        "case",
        "esac",
        "for",
        "select",
        "while",
        "until",
        "do",
        "done",
        "in",
        "function",
        "time",
        "coproc",
    }
)

_NAME = re.compile(r"[a-z][a-z0-9_.+-]*")


def base_commands() -> frozenset[str]:
    """The base set docs/dependencies.md lists under "Base commands", one `name` per item."""
    text = (ROOT / "docs" / "dependencies.md").read_text(encoding="utf-8")
    section = text.split("## Base commands", 1)[1].split("\n## ", 1)[0]
    return frozenset(re.findall(r"`([a-z][a-z0-9_.+-]*)`", section))


def _library_functions() -> frozenset[str]:
    names: set[str] = set()
    for path in (ROOT / "lib" / "bash").glob("*.sh"):
        names.update(re.findall(r"^([A-Za-z_]\w*)\(\)", path.read_text(encoding="utf-8"), re.M))
    return frozenset(names)


_HEREDOC = re.compile(r"<<-?\s*['\"]?(\w+)['\"]?")
_BLANKED = (("$((", "))"), ("((", "))"), ("[[", "]]"))


def _line_end(text: str, i: int) -> int:
    end = text.find("\n", i)
    return len(text) if end < 0 else end


def _skip_heredoc(text: str, i: int, word: str) -> int:
    """The index after the here-document body that starts at `i` and ends at a line `word`."""
    while i < len(text):
        end = _line_end(text, i)
        if text[i:end].strip() == word:
            return end + 1
        i = end + 1
    return i


def _double_quoted(text: str, i: int, out: list[str]) -> int:
    """Read the double-quoted text from `i` (after the quote); keep only its `$(...)` code."""
    while i < len(text) and text[i] != '"':
        if text[i] == "\\":
            i += 2
        elif text.startswith("$(", i) and not text.startswith("$((", i):
            depth, j = 1, i + 2
            while j < len(text) and depth:
                depth += {"(": 1, ")": -1}.get(text[j], 0)
                j += 1
            out.append(" ; " + _code_of(text[i + 2 : j - 1]) + " ; ")
            i = j
        else:
            i += 1
    out.append(" ")
    return i + 1


def _skip_unquoted(text: str, i: int, out: list[str]) -> int | None:
    """Past a comment, `(( ))`, `$(( ))`, `[[ ]]` or here-document at `i`; None if none."""
    if text[i] == "#" and (i == 0 or text[i - 1] in " \t\n;"):
        return _line_end(text, i)
    for opener, closer in _BLANKED:
        if text.startswith(opener, i):
            end = text.find(closer, i + len(opener))
            out.append(" true ")
            return len(text) if end < 0 else end + len(closer)
    match = _HEREDOC.match(text, i)
    if match is None:
        return None
    eol = _line_end(text, i)
    out.append(text[match.end() : eol] + "\n")
    return _skip_heredoc(text, eol + 1, match.group(1))


def _code_of(text: str) -> str:
    """`text` with what is not code blanked.

    Comments, quoted text, here-documents, `(( ))`, `$(( ))` and `[[ ]]` are blanked. A
    `$(...)` inside double quotes is kept, and the quotes around it are dropped, so its
    commands are read.
    """
    out: list[str] = []
    i = 0
    while i < len(text):
        c = text[i]
        if c == "'":
            end = text.find("'", i + 1)
            i = len(text) if end < 0 else end + 1
            out.append(" ")
        elif c == '"':
            i = _double_quoted(text, i + 1, out)
        elif c == "\\":
            out.append(" ")
            i += 2
        elif (after := _skip_unquoted(text, i, out)) is not None:
            i = after
        else:
            out.append(c)
            i += 1
    return "".join(out)


_COMMAND_START = re.compile(
    r"(?:^|[;&|({`!]|\$\(|\b(?:then|do|else|elif|if|while|until|xrun|exec|time)\b)\s*"
    r"((?:[A-Za-z_]\w*=\S*\s+)*)([^\s;&|()<>`]+)",
    re.MULTILINE,
)
_CHECKED_NAME = re.compile(
    r"(?:^|[;&|({!]|\bif|\bthen)\s*(?:have|require|command -v)\s+(?:--\s+)?"
    r"([a-z][a-z0-9_.+-]*)\b",
    re.MULTILINE,
)


def shell_commands(path: Path) -> set[str]:
    """The external commands the shell script at `path` runs (see the module docstring)."""
    text = path.read_text(encoding="utf-8")
    own = set(re.findall(r"^\s*([A-Za-z_]\w*)\(\)", text, re.M))
    # The names given to have, require and command -v, read in the code with its quotes kept,
    # so a message that says "have" or "require" is not read as one.
    unquoted = re.sub(r"\"([a-z][a-z0-9_.+-]*)\"", r"\1", text)
    found = set(
        _CHECKED_NAME.findall("\n".join(line.split(" #")[0] for line in unquoted.splitlines()))
    )
    code = _code_of(text)
    # An array's elements are words, not commands: `args=(create --list)`, `a+=(x)`.
    code = re.sub(r"(\w)\+?=\([^()]*\)", r"\1=x", code)
    # A case pattern ends with ")": "  critical) ...". Blank each one so it is not a command.
    code = re.sub(r"^\s*[^\s()|]+(?:\s*\|\s*[^\s()|]+)*\)", " ", code, flags=re.M)
    for match in _COMMAND_START.finditer(code):
        word = match.group(2)
        if _NAME.fullmatch(word) and word not in BASH_BUILTINS and word not in own:
            found.add(word)
    return found - _library_functions() - base_commands()


def _argv_head(node: ast.AST) -> str | None:
    """The command a list literal names when it reads as an argv: `["restic", "snapshots"]`."""
    if not isinstance(node, ast.List) or len(node.elts) < 2:
        return None
    first = node.elts[0]
    if isinstance(first, ast.Constant) and isinstance(first.value, str):
        return first.value if _NAME.fullmatch(first.value) else None
    return None


def _looked_up(node: ast.AST) -> str | None:
    """The name given to `shutil.which`, `have` or `require`."""
    if not isinstance(node, ast.Call) or not node.args:
        return None
    func = node.func
    name = func.attr if isinstance(func, ast.Attribute) else getattr(func, "id", "")
    arg = node.args[0]
    if name in {"which", "have", "require"} and isinstance(arg, ast.Constant):
        return arg.value if isinstance(arg.value, str) else None
    return None


def python_commands(path: Path) -> set[str]:
    """The external commands the Python script at `path` runs (see the module docstring)."""
    found: set[str] = set()
    for node in ast.walk(ast.parse(path.read_text(encoding="utf-8"))):
        for name in (_argv_head(node), _looked_up(node)):
            if name is not None:
                found.add(name)
    return found - base_commands()


def _scripts() -> list[Path]:
    listed = subprocess.run(  # noqa: S603 - fixed argv
        ["git", "-C", str(ROOT), "ls-files", "--", "scripts"],  # noqa: S607
        check=True,
        capture_output=True,
        text=True,
    ).stdout.splitlines()
    return [ROOT / name for name in listed if name.endswith((".sh", ".py"))]


@pytest.mark.requires("git")  # lists the tracked scripts
def test_every_command_a_script_runs_is_declared() -> None:
    scripts = _scripts()
    found: list[str] = []
    seen = 0
    for path in scripts:
        header = read_script(path)
        assert header is not None, path
        runs = shell_commands(path) if path.suffix == ".sh" else python_commands(path)
        seen += len(runs)
        missing = sorted(runs - set(header.deps_required) - set(header.deps_optional))
        if missing:
            found.append(f"{path.relative_to(ROOT)}: {' '.join(missing)}")

    # Fifty scripts and the commands they run: a sweep that matched nothing would pass.
    assert len(scripts) >= 50
    assert seen >= 60
    assert found == []


def test_the_base_set_is_read_from_the_documentation() -> None:
    assert {"cat", "mktemp", "sort"} <= base_commands()
    assert "rsync" not in base_commands()


_EXTRACTOR_CASES: list[tuple[str, set[str]]] = [
    ('rsync -a -- "$a" "$b"\n', {"rsync"}),
    ('out="$(jq -r . "$f")"\n', {"jq"}),
    ('note "see rsync docs"  # rsync is mentioned\n', set()),
    ("cat <<EOF\nrsync in a heredoc\nEOF\n", set()),
    ("case $x in\n  critical) n=1 ;;\nesac\n", set()),
    ("if have pv; then x=1; fi\n", {"pv"}),
    ("LC_ALL=C sort -z f | gzip >o\n", {"gzip"}),
    ("((i++))\n[[ -n $x ]] && tar -cf a b\n", {"tar"}),
]


@pytest.mark.parametrize(("text", "expected"), _EXTRACTOR_CASES)
def test_the_shell_extractor_reads_commands_and_nothing_else(
    tmp_path: Path, text: str, expected: set[str]
) -> None:
    script = tmp_path / "x.sh"
    script.write_text(text, encoding="utf-8")
    assert shell_commands(script) == expected


def test_the_python_extractor_reads_argv_lists_and_which(tmp_path: Path) -> None:
    script = tmp_path / "x.py"
    script.write_text(
        'import shutil\nsubprocess.run(["restic", "snapshots"])\nshutil.which("borg")\n'
        'names = ["just", "words"]\n',
        encoding="utf-8",
    )
    # "just" heads a list too: the extractor cannot tell a list of words from an argv, so the
    # scripts keep argv lists to commands; a false finding here is a header to fix or a list
    # to name differently, said in review.
    assert python_commands(script) >= {"restic", "borg"}
