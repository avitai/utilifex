# Style guide

How code in this repository is written, for both languages. The commit hooks
check what a tool can check; run `make lint` before opening a pull request.

## Bash

### Required header

Every shell script under `scripts/<category>/` starts with:

```bash
#!/usr/bin/env bash
#
# Purpose: <one-line description>
# Tags: comma,separated,tags
# Deps-Required: cmd1 cmd2
# Deps-Optional: cmd3
# OS: linux | darwin | both
# Status: released | held
# Held-Reason: <one line; required with Status: held>
#
# Description:
#   What problem this solves, and what it leaves alone.
#
# Examples:
#   ./script.sh -h
#   ./script.sh --dry-run --json-report=/tmp/r.json
#
set -Eeuo pipefail
```

`bin/new-script` writes this header for you. The fields the tools read
(`find-script`, `gen-index`, `check-deps`, `threat-model-check` and
`bin/install.sh`, through `src/utilifex/headers.py` and
`lib/bash/headers.sh`, which read a header by one rule):

| Field | Holds |
|---|---|
| `Purpose` | One line saying what the script does |
| `Tags` | Comma-separated search tags |
| `Deps-Required` | The commands the script cannot run without |
| `Deps-Optional` | The commands it uses when they are installed |
| `Python-Environment` | `required` in a shell script that runs code under the clone's interpreter, `.venv/bin/python` (`config-validator.sh` (held)); `bin/install.sh` then makes that environment, as it does for a Python script. Left out otherwise |
| `OS` | `linux`, `darwin` or `both` |
| `Status` | `released`, or `held`: see [Release status](#release-status) |
| `Held-Reason` | With `Status: held`, one line saying why |

`threat-model-check` reports a missing `Status`, any value but `released`
or `held`, and `held` without a `Held-Reason`. The helpers under
`lib/bash/` are sourced, not run: they start with
`# shellcheck shell=bash` and carry no such header.

### Release status

The toolkit is published in stages: a script that has not yet passed review
stays in the repository, visible and marked as held, until it does. A held
script's header says `Status: held` and gives a one-line `Held-Reason:`.
`bin/new-script` writes `Status: held` with the reason
`new: not yet reviewed`, so every new script starts held.

A script is held when an adversarial review can make it, with tools that
work correctly and input a user can supply, (1) delete, overwrite or push
something it was not asked to, (2) run a value as a command or pass it to
another tool as an option, or (3) exit 0, or report success, "OK" or no
findings, for a result it did not obtain. A tool that exits 0 while printing
wrong output is not such an input: the scripts check the shape of what they
read where that is cheap, and such a case is recorded as a note and does not
hold a script. A held script is released when a review of that script finds
none of the three; the
[contributing guide](development/contributing.md#from-held-to-released)
says how. A held script:

- says so on the first line of its `--help`, with the reason
  (`HELD, not yet released: REASON`), and once more, as a WARN line, on every
  run, and then runs: `args_parse_common` does both for a shell script and
  `utilifex.cli` for a Python one, from the script's own header;
- is not installed by `bin/install.sh` unless it is given
  `--include-held`, and a launcher the installer wrote for it before it was
  held is removed (a file anyone else put there is left alone); `--list` and
  `--dry-run` show each script's status;
- is listed in its category's index under the heading
  "Held, not yet released", with its reason, and `bin/find-script` shows
  the status and filters on it (`--status held`);
- keeps its tests, which CI runs as it runs any other script's.

A `Status` that is missing or is neither `released` nor `held` is an error,
never read as either state: the shell and Python runtimes exit 2 naming the
file, and `bin/install.sh` installs and removes nothing for that script,
names it and exits 2. All three read the status by one rule
(`header_status` in `lib/bash/headers.sh`, `release_status` in
`src/utilifex/headers.py`).

Wherever a page names a held script (a category `README.md`, a recipe, a
page under `docs/`), the same paragraph says so: put the marker `(held)`
right after its name, as in "`foo.sh` (held)", which renders as plain text.
A list item, a table row and a fenced code block each count as one paragraph;
in a code block, a comment such as `# foo.sh is held` marks it. The same
holds for every other file a reader is offered a script in: the issue and
pull-request templates under `.github/`, the `--help` text and header
examples of another script or of a `bin/` tool (a comment marker starts a
line there, so a lone `#` line ends a paragraph), the `mkdocs.yml` nav and
the `Makefile`'s help. `tests/ci/test_repo_rules.py` fails when a held script
is named in a paragraph without the word "held".

### Strict mode and traps

Start with `set -Eeuo pipefail` and, after sourcing `lib/bash/traps.sh`,
call `trap_init` first in `main`, before `log_init` and any other work, as
the template does. Register cleanup as a command and its arguments,
`cleanup_push rm -rf -- "$tmp"`: the words are stored as they are and run
without `eval`, so a path holding a quote or `$(...)` stays a path. The
registered commands run in reverse order on exit, on error and on `HUP`,
`INT`, `TERM` or `PIPE`; one that fails is reported at WARN and the exit
status stays the script's. `HUP`, `INT` and `TERM` end the run with 130 and,
when a report is under way and `--json-report` was given, write it as a
failure naming the signal ("interrupted by SIGHUP"); an unexpected failure
writes it with 2. `PIPE` (a closed standard output, how a filter learns its
reader has gone) runs the cleanup and ends the run with 141, the 128 + 13 the
shell reports for it, with no message and no report. A script started with
`SIGPIPE` ignored, by a parent that ignores it (a CI runner, some service
managers, a Python program that execs it), receives no signal and cannot
restore it ("Signals ignored upon entry to the shell cannot be trapped or
reset", `man bash`): its write fails as any write fails, and the run ends as
GNU coreutils end theirs under an ignored `SIGPIPE` (`seq: write error:
Broken pipe` and their failure status): bash's "write error: Broken pipe",
the cleanup, the report as a failure, and exit 2.

With `set -E` the ERR trap is inherited by command substitutions, process
substitutions, subshells and background jobs (`man bash`, `set -E`). The
handlers act only in the shell that called `trap_init` (compared by
`$BASHPID`): a failure in a child ends that child with the failing
command's status, runs no cleanup and writes nothing, and the parent decides
what the child's status means.

`set -e` does not see a failure in the test of an `if`, `while` or `until`,
in a `&&` or `||` list except its last command, under `!`, or in a pipeline
stage other than the last when `pipefail` is off; nor does the ERR trap
(`man bash`, `trap`). `traps.sh` does not set `pipefail`: the script's own
`set -Eeuo pipefail` does. Of these the strict shellcheck options flag a
function called in an `if`, `&&`, `||` or `!` (SC2310, which also means
`set -e` is off inside that function), a `!` that is not a condition
(SC2251) and a command substitution whose status the command around it
masks (SC2312). A plain command in a test or a list, and a pipeline without
`pipefail`, are not flagged: read the status there by name.

### Sourced helpers

Every shell script sources the helpers in `lib/bash/`. The generated script
finds that directory by walking up from its own; `UTILIFEX_LIB_BASH`
overrides the search. The helpers:

| Helper | API highlights |
|---|---|
| `log.sh` | `log_init NAME` (the log under `$LOG_DIR`, by default `$XDG_STATE_HOME/utilifex/logs`; a `LOG_DIR` that is not absolute is ignored with one WARN, as the XDG Base Directory Specification treats a relative path; the file is appended to, never truncated; a log that cannot be written leaves the run logging to the console, with one WARN), `log_level_known LEVEL`, `note`, `warn`, `die`, `debug`, level filtering via `$UTILIFEX_LOG_LEVEL`; `fail MESSAGE [STATUS]` ends a run that could not do its job: logs, records the error, writes the report as `failure` and exits STATUS (default 2); `record_error MESSAGE` notes one item that could not be done (a warning and a report error) and carries on, for a run that finishes and then exits 2 |
| `portable.sh` | `have CMD`, `require CMD HINT`, `path_operand VAR PATH` (PATH as an operand no command reads as an option and `find` never reads as an expression: `./PATH` unless PATH begins with `/`), `physical_path PATH`, `overlap_refusal SRC DST` (why a copy between two local paths must be refused: one is the other or inside it), `timeout_command` (`timeout`, else Homebrew's `gtimeout`), `is_integer VALUE`, `now_iso`, `now_epoch`, `hash_key` (each holds what its command printed to its shape, a UTC time, a whole number of seconds, a hexadecimal digest, and returns 1, saying why on stderr, when it is not: a command's exit status alone is never taken as its result), `is_local PATH` (remote when a colon has no `/` before it, as rsync and rclone read a path: `./a:b` and `/abs/a:b` are local), `os_kind`, `sed_inplace`, `file_mode PATH`, `file_size PATH`, `file_mtime PATH` (GNU or BSD `stat`, following a link), `count_lines` (a bare `wc -l`), `parse_size SIZE` (bytes of `512`, `4k`, `10M`, refusing a size past 2^63 - 1 bytes); refuses a bash older than 4.3 with exit 2 |
| `traps.sh` | `trap_init`, `cleanup_push CMD [ARG...]` (kept word for word, never evaluated), `cleanup_run`; a command that fails unexpectedly ends the run with 2, its own status in the message; `HUP`, `INT` and `TERM` with 130, `PIPE` with 141; the report, when one is under way, is written as a failure; in a child shell a failure ends only the child |
| `files.sh` | `collect_files ARRAY ERRORS DIR [TEST...]` (what `find -H` lists, NUL-separated and sorted, with what it could not read in ERRORS; DIR reaches `find` through `path_operand`, so a DIR named `-delete` or `!` is never an expression; returns 1 for a DIR that is missing or not a directory, and when `sort` prints anything but the entries `find` printed, each as often, in byte order), `output_check DEST` (refuse now, before any work, a DEST the run writes only at its end), `output_begin VAR DEST` and `output_commit TMP DEST` (an output written whole or not at all: a replaced file keeps its mode, a new one gets the umask's; a DEST that is a directory, a symbolic link, any other file that is not a regular one (a FIFO, `/dev/null`) or in a missing or unwritable directory is refused; over a hard-linked file the rename replaces this name only, as GNU `sed -i` and rsync without `--inplace` do), `output_begin_partial VAR DEST` and `output_commit_partial TMP DEST` (as `output_begin` and `output_commit`, and what was written is kept however the run ends: a series of samples; a series with no sample is none, so an empty one is never renamed over DEST) |
| `sampling.sh` | `sampling_validate DURATION INTERVAL`, `sampling_run DURATION INTERVAL CALLBACK`: a sample every INTERVAL seconds for DURATION, with no clock read |
| `git.sh` | `git_require_work_tree`, `git_require_repository`, `git_require_remote NAME`, `git_tree_is_clean` (a clean tree prints `git status --porcelain=v2 --branch`'s branch header and nothing else; no header is a failure, exit 2) |
| `dryrun.sh` | `dry_run_validate` (DRY_RUN from the environment is `1`, `0`, empty or unset; anything else exits 2), `xrun CMD ...`, `would_run`, `dry_run_banner` (named `xrun` because `run` is a bats keyword) |
| `json.sh` | `report_init`, `report_set_param`, `report_set_count` (a whole number from -(2^63 - 1) to 2^63 - 1 in its canonical spelling; anything else is refused with status 2, as `utilifex.report` refuses it), `report_add_error`, `report_add_warning`, `report_finalize`, `report_emit PATH`; control characters are escaped and bytes that are not UTF-8 written as `\xHH`, as `utilifex.report` writes them |
| `headers.sh` | `header_field VAR FILE FIELD` sets VAR to a field of a script's header, read as `src/utilifex/headers.py` reads it (the first value in the first 60 lines); `header_status STATUS REASON FILE` reads the release status, the one reader `args.sh` and `bin/install.sh` use (`release_status` in `headers.py` for `utilifex.cli`): a `Status` that is missing or neither `released` nor `held` returns 1, never either state |
| `args.sh` | `args_value_options OPTION...` names the script's options that take their value as the next word; `args_stop_at_first_operand`, in a script whose operands are a command line to run, ends the universal flags at the first operand; `args_parse_common "$@"`, which handles the universal flags below, marks a held script (its `--help` starts `HELD, not yet released: REASON`, and a run warns once), refuses a `DRY_RUN` that is not 0 or 1, and refuses a `--json-report` path `output_check` refuses, before any work; `require_value "$@"` in a value-taking option's case arm; `require_choice NAME VALUE CHOICE...`; `is_integer VALUE` (portable.sh's) and `require_integer NAME VALUE [MIN [MAX]]`, `is_number VALUE` and `require_number NAME VALUE`, called before a value reaches arithmetic, where bash would evaluate it or wrap a number past 2^63 - 1; `severity_rank LEVEL` for `--fail-on` |
| `targets.sh` | `parse_host_port TARGET [DEFAULT_PORT]` sets `TARGET_HOST` and `TARGET_PORT` from `host:port`, `host` or `[v6addr]:port`, refusing a target no command should be given; `remote_refusal SPEC` says why the host, user or remote name of a remote path (`host:path`, `user@host:path`, `ssh://`, `sftp:`, `rclone:`, `remote:path`) may not be handed to ssh, rsync, rclone, restic or borg: one that begins with `-`, which ssh reads as an option, or holds a character `parse_host_port` refuses; `require_remote OPTION SPEC` exits 2 with it. Every script that hands such a path on calls it before any work (`utilifex.portable.remote_refusal` in Python) |

### Universal CLI flags

Every script accepts:

| Flag | Effect |
|---|---|
| `-h`, `--help` | Print usage and exit 0 |
| `--version` | Print `<name> <version>` and exit 0, the name being the file's without its extension: `rsync-resumable 0.1.0`, `registry-cleanup 0.1.0`. The tools under `bin/` answer it the same way |
| `-n`, `--dry-run` | Set `DRY_RUN=1` and print what would change instead of changing it: a dry run creates, removes and rewrites nothing. `DRY_RUN=1` in the environment does the same; `DRY_RUN` may be only `1`, `0`, empty or unset, in both languages, and any other value (`true`, `yes`) exits 2 before any work. The command line wins: `--dry-run` over `DRY_RUN=0`, `--no-dry-run` (Python) over `DRY_RUN=1` |
| `--json-report=PATH` | Write a [schema v1](architecture.md#json-report-schema-v1) report to `PATH`; a `PATH` that could not be written (a directory, a link, a FIFO, a missing directory) is refused with exit 2 before any work |
| `--log-level=LEVEL` | DEBUG, INFO (the default), WARN or ERROR, any case; any other value, here or in `UTILIFEX_LOG_LEVEL`, is refused with status 2 |

One rule, in both languages, for every option, the universal ones and a
script's own alike: an option is read anywhere before `--`, before, between
or after the operands and after a subcommand, as getopt(3) reads options
("By default, getopt() permutes the contents of argv as it scans, so that
eventually all the nonoptions are at the end"). So
`worktree-helper.sh clean --dry-run` and `image-vuln-scan.sh nginx:1.25
--dry-run` are dry runs. Never read as an option:

- a word after `--`, which ends the options;
- the value of a value-taking option: a shell script names its own with
  `args_value_options` before calling `args_parse_common`, so `--source -h`
  is a `--source` of `-h`;
- in a script whose operands are a command line to run, any word from the
  first operand on. Such a script declares `args_stop_at_first_operand`
  beside `args_value_options`, getopt's other form ("option processing
  stops as soon as a nonoption argument is encountered"), as `env`, `sudo`,
  `time` and `strace` read theirs: `strace-summary.sh sort -n FILE` traces
  `sort -n FILE`, and `strace-summary.sh -n sort FILE` is a dry run.

`tests/ci/test_repo_rules.py` checks that each shell script's
`args_value_options` names match the options its parser reads a value for,
and that a script declares `args_stop_at_first_operand` exactly when its
parser keeps the words from its first operand on as a command. A Python
script gets the same rule from `utilifex.cli.build_app`; an app with
subcommands passes `subcommands=True`, and each subcommand reads its options
after its name, with the universal ones declared on both.

### Conventions checklist

- Use `[[ ]]`, not `[ ]`.
- Declare every function variable `local`.
- Expand an array that may be empty as `"${arr[@]+"${arr[@]}"}"`, so it
  survives `set -u`.
- Use `printf`, not `echo -e`, for anything beyond plain text.
- Make re-runs safe. A script that keeps state between runs keeps it in a
  directory keyed by `hash_key`, under the XDG Base Directory Specification's
  cache directory, as `ultra-copy.sh` does under
  `${XDG_CACHE_HOME:-$HOME/.cache}/utilifex/ultra-copy/<hash>/`, keyed by source
  and destination; never beside the script, which an installed copy's users
  cannot write. A dry run neither creates nor removes it.
- Exit with the statuses in
  [Reporting what could not be done](#reporting-what-could-not-be-done).

### Linters

The commit hooks run:

- On `scripts/`, `lib/` and the tools under `bin/`: `shellcheck -x
  --severity=style -e SC1091 -o check-extra-masked-returns
  -o check-set-e-suppressed`. That is every
  check shellcheck has, the optional ones included. The optional ones
  (SC2310, SC2311, SC2312) report a command whose failure is masked, which
  is the standing check behind
  [Reporting what could not be done](#reporting-what-could-not-be-done).
- On tests and the CI's own scripts: `shellcheck -x --severity=warning
  -e SC1091`. A test reads a command's output inside `[[ ]]` on purpose.
- `shfmt -i 2 -ci -s -w`

### Suppressions carry their reason

In `scripts/`, `lib/`, `src/` and `bin/`, every suppression carries its
reason: `|| true`, `|| :`, `|| echo`, `2>/dev/null`, a bare
`except Exception`, `# shellcheck disable=`, `# noqa`, `# type: ignore` and
`# pyright: ignore`. The reason is words in a comment on the same line,
after the suppression (a directive's codes alone are not a reason:
`# noqa: S603 - argv list, no shell`), or a comment line directly above it.
A reason is at least four words: `tests/ci/test_repo_rules.py` enforces that
floor, which turns away `# ok` and `# xx`; whether the reason is a good one
is for review.

## Reporting what could not be done

This section applies to every script, shell or Python.

A script that could not read or do something says so and exits non-zero.
It never reports a result it did not obtain: no default value in place of
one that could not be read, and no "0 findings" from a scan that did not
run. This is POSIX's rule for utilities (XCU 1.4, "Consequences of
Errors"): write a diagnostic to standard error, carry on with the next
item, and make the final exit status say that an error occurred.

### Exit statuses

| Status | Meaning |
|---|---|
| 0 | Everything asked for was done, and a check found nothing. |
| 1 | The script did its whole job and has something to report: a check found a problem, or a target it probed is down, unreachable or timed out. |
| 2 | The script could not do its job, or could do only part of it: invalid arguments, a missing command, a file or directory it could not read, a tool that failed to run, output it could not parse. |
| 130 | Interrupted: `HUP`, `INT` or `TERM`, in both languages. |
| 141 | A shell script's standard output was closed (`PIPE`): its reader has gone, as for any filter. With `SIGPIPE` ignored by the script's parent the closed output is a failed write instead, and the run exits 2 (see [Strict mode and traps](#strict-mode-and-traps)). |

`grep`, `diff` and `shellcheck` use the same three-way split. Where both 1
and 2 apply, exit 2: a result from an incomplete run is not to be relied on.
The JSON report's `status` is `failure` for either, with the reason in
`errors`.

A host or service that does not answer is a finding (status 1), as in the
Monitoring Plugins guidelines: the probe ran and that is its result. The
probe's own tool being missing or failing to start is status 2.

### What follows from it

- **Finish, then fail.** When one item of several cannot be read (a
  directory, a host, a manifest), report it, do the rest, and exit 2.
  Stop early only where going on would be unsafe.
- **A tool's exit status is read, not passed on and not discarded.** Each
  status the tool documents is mapped to 0, 1 or 2 by name. `|| true`,
  `2>/dev/null` and `|| echo <default>` need a comment that says which
  outcome is being accepted and why it is not a failure, for example
  `grep` exiting 1 for no match.
- **A missing value is not zero.** A measurement that is absent or cannot
  be parsed is status 2, unless the tool's documentation says absence is
  a normal state, in which case the script tests for that state by name.
- **Arguments are validated before any work.** An unknown option, an
  unknown value for an option, or an option given without its value is
  status 2 with a message that names it.
- **Anything that deletes or overwrites is opt-out-proof.** It refuses an
  empty or missing source, passes the underlying tool's own delete limit,
  never acts on a path outside the one it was given, and handles any file
  name, a newline included, by reading names null-separated.
- **Values from the command line reach other commands as arguments**,
  after `--` where the command accepts it, never as part of a string that
  a shell evaluates. A path given to a command that has no `--` (`find`)
  goes through `path_operand`, so `-delete` or `!` is a path.
- **Paths a run writes at its end are checked at its start**
  (`output_check`, `check_destination`): no run does its work and then
  fails to deliver it.

## Python

### Toolchain

| Tool | Role |
|---|---|
| `uv` | Package manager: `uv sync --locked --extra dev` |
| `ruff` | Lint and format; no function over a cyclomatic complexity of 10 |
| `pyright` | Type checker, in strict mode, over `src/`, `tests/` and `scripts/` |
| `pytest` | Test runner; `pytest-cov` holds coverage of `src/utilifex/` and the Python scripts at 80% or more |
| `interrogate` | Docstring coverage, 80% or more |
| `bandit` | Security lint |
| `pip-audit` | Known-vulnerability scan of the lock, in CI |

Tool configuration lives in `pyproject.toml`, except the commit hooks,
which `.pre-commit-config.yaml` configures.

### Required header (module docstring)

```python
"""Purpose: one-line description.

Tags: comma,separated
Deps-Required: restic
Deps-Optional:
OS: both
Status: released
"""
```

`bin/new-script --python` writes this for you.

### CLI base

Every Python script under `scripts/` builds its command line on
`utilifex.cli`. Script-specific options come first, the universal ones last,
and `prepare_context` runs before `get_context`:

```python
import typer

from utilifex.cli import (
    DryRun,
    JsonReport,
    LogLevel,
    ShowVersion,
    build_app,
    finalize_report,
    get_context,
    prepare_context,
)
from utilifex.report import Report

app = build_app(name="my-tool", category="git")


@app.callback(invoke_without_command=True)
def main(
    ctx: typer.Context,
    # script-specific flags first:
    path: str = typer.Argument(..., help="Target path."),
    # universal flags last:
    dry_run: DryRun = False,
    json_report: JsonReport = None,
    log_level: LogLevel = "INFO",
    version: ShowVersion = False,
) -> None:
    prepare_context(
        ctx, name="my-tool", category="git",
        dry_run=dry_run, json_report=json_report, log_level=log_level,
    )
    cli = get_context(ctx)
    report = Report.start("my-tool", "git")
    # ... work ...
    finalize_report(report, "success", 0, json_report=cli.json_report)


if __name__ == "__main__":
    app()
```

`build_app` returns a `ScriptApp`, which ends every run the way
[Reporting what could not be done](#reporting-what-could-not-be-done) says,
in one place: `SIGHUP`, `SIGINT` and `SIGTERM` raise `utilifex.cli.Interrupted`
where the program is, so `finally` blocks and context managers run (a
temporary file or directory is removed), and the run exits 130 with the
report written as a failure naming the signal. An exception a script lets
escape is a bug: it is logged at ERROR as "internal error: TYPE: MESSAGE",
the report is written as a failure, the run exits 2, and the traceback is
logged only at `--log-level=DEBUG`. `prepare_context` refuses a
`--json-report` path `utilifex.files.check_destination` refuses, and reads
`DRY_RUN` as `dry_run_validate` does. A path from the command line is
examined with `utilifex.files.input_problem`, not `Path.is_file()`, which
raises for a name too long rather than answering.

### Type annotations

Pyright runs in **strict mode**: annotate every parameter and return type.
Start each module with `from __future__ import annotations`.

### Imports and idioms

- `pathlib.Path` for filesystem paths, never string concatenation.
- Run commands with an argument list, never `shell=True`.
  `utilifex.proc.run` also honours `--dry-run`. If you call
  `subprocess.run` directly, check `--dry-run` yourself before any command
  that changes state.
- Diagnostics go through `logging`, via `utilifex.log.get_logger(__name__)`,
  never `print()`.
- `@dataclass(frozen=True, slots=True)` for data containers.
- No mutable default arguments; use `None` and create the value in the body.
- Never `from module import *`.

### Tests

- `pytest`, with the markers `slow`, `manual` and `requires`.
- A test that drives a development prerequisite (`DEVELOPMENT_PREREQUISITES`
  in `src/utilifex/deps.py`) names it with `@pytest.mark.requires("NAME")`:
  a run whose tests drive one the machine lacks stops before its first
  test, naming the remedy (see the
  [contributing guide](development/contributing.md#when-a-tool-is-missing)).
- A test skips only for one of two reasons, given exactly: `Linux only`,
  off Linux, or `TOOL IS installed; this test only runs on hosts without
  TOOL`, where TOOL is installed. Never for want of a tool: a bash older
  than 4.3, restic or jq is a missing prerequisite, not a reason to skip.
- Write files under the `tmp_path` fixture, never inside the repository.

## Markdown

- ATX headings (`# Heading`, not underlines).
- Fenced code blocks with a language.
- Blank lines around tables.

`markdownlint` runs as the `markdownlint-fix` commit hook with line length (MD013), inline HTML
(MD033) and the first-line heading rule (MD041) turned off.

## Commits

- [Conventional Commits](https://www.conventionalcommits.org/), checked by
  the `commit-msg` hook.
- Allowed types: `feat`, `fix`, `docs`, `style`, `refactor`, `perf`,
  `test`, `build`, `ci`, `chore`, `revert`.
- Keep the first line to 72 characters or fewer; the body explains *why*,
  not *what*.
