# Contributing

This page is the one place that says how to work on `utilifex`: what you need,
how to set up, how to check a change, and how to send it.

## Prerequisites

The tools the workflow needs beyond the Python lock are one list,
`DEVELOPMENT_PREREQUISITES` in `src/utilifex/deps.py`: `git`, `make`,
[`uv`](https://docs.astral.sh/uv/) (which installs Python and the
development tools), `bash` 4.3 or later (which `lib/bash`, `bin/new-script`
and every script it generates need; on macOS, `brew install bash`), `bats`
1.8.0 or later with `ps` or `pkill`, `jq`, and the tools a test runs for
real because a stand-in cannot show what it tests (`rclone`, `restic`,
`rsync` 3.1, and on Linux `strace`). A tool every test of which drives a
stand-in is not on the list: `gdb`, `openssl`, `ninja`, GNU `parallel` and
`hyperfine` are not needed to run the tests. CI installs the same list: each
entry says which test suite drives it, and the packages CI's jobs install
are held to what the list gives that suite on that platform
(`tests/lib/test_deps.py`).

## Bootstrap

```bash
git clone https://github.com/avitai/utilifex.git
cd utilifex
make venv install-dev
make setup-check
```

`make venv` creates `.venv`. `make install-dev` installs the package, in
editable form, and the development and docs tools from the lock, then
installs the commit hooks. Run `make setup-check` before the first test run,
and again after a change to the list: it names each prerequisite that is
missing or too old, says what needs it, and prints the command that
installs it: `apt-get` on Debian and Ubuntu, `brew` on macOS, `apk` on
Alpine. `bin/check-deps --setup` exits 1 when something is missing (`make`
reports the failed target with its own status, 2) and 0 when nothing is;
`--platform` asks for another platform, and `--suite pytest` or `--suite
bats` for what one suite's tests drive.

## Activate

```bash
source .venv/bin/activate
```

The `make` targets use `.venv` directly, so activation is only needed to run
a tool or a Python script by hand.

## Verify

Run these to green before sending a change:

```bash
make lint             # every commit hook except gitleaks, over the whole tree
make typecheck        # pyright in strict mode
make test             # every test: pytest and bats over tests/
make gen-index-check  # the per-category indices match the script headers
```

`make lint-strict` runs gitleaks too; building it needs Go.

### When a tool is missing

A test never skips for want of a tool; it requires the tool, and a run
that lacks one stops before its first test with one message. The rule:

- A test that drives a development prerequisite names it:
  `@pytest.mark.requires("restic")`, or a module's `pytestmark`. Once
  pytest has selected the tests to run, it checks the prerequisites they
  name, for this platform only (one that only other platforms need is not
  asked for), with the code `make setup-check` runs (`utilifex.deps`).
  When one is missing it stops the run, status 4, listing each one
  missing, what needs it, the command that installs it here, and `make
  setup-check` (`tests/prerequisites.py`). A run that selects only tests
  that drive nothing, one pure-Python test file for example, runs on any
  machine.
- A run of the whole bats suite (`make test-bash`, `bats -r tests`) checks
  everything the bats tests drive on this platform before its first test,
  the same way (`tests/setup_suite.bash`). bats reads that file only for a
  run given the `tests` directory, so a run of one `.bats` file checks
  nothing first; a test of a missing tool then fails on its own, and a
  script that needs a newer bash says so (`lib/bash/portable.sh`).

The only skip reasons allowed anywhere in the tests are `Linux only` (off
Linux, for a test of what only Linux has) and `TOOL IS installed; this test
only runs on hosts without TOOL` (where TOOL is installed, for a test of
what happens without it). `.github/scripts/check-skips.sh` refuses any
other skip in a CI run's output, and `tests/ci/test_repo_rules.py` holds
every skip in the test sources to the same two.

## Making a change

1. Branch from `main`.
2. For a new script, generate the skeleton with its header and library
   wiring: `make new-script CATEGORY=git NAME=my-script LANG=bash` (or
   `LANG=python`). Write its tests under `tests/scripts/<category>/`. The new
   script starts held: add it to `HELD_SCRIPTS` in `tests/ci/test_repo_rules.py`.
3. Keep one concern to a pull request. A new script and a refactor of an
   unrelated helper are two pull requests.
4. Every script under `scripts/<category>/` carries the standard header
   (see the [style guide](../style.md)); `bin/find-script` and
   `bin/gen-index` read it. Run `make gen-index` after changing a header.
5. Add an entry under `[Unreleased]` in `CHANGELOG.md` for a change to
   `scripts/`, `lib/`, `bin/` or `src/`; a check on the pull request requires
   it. Until 0.1.0 is tagged, `[Unreleased]` describes that first release:
   change its description (a script added, renamed, released or held)
   rather than adding a "Fixed" or "Changed" entry for something no release
   has shipped.
6. Run the checks under [Verify](#verify), then open the pull request.

## From held to released

The toolkit is published in stages. A script that has not passed review is
held: its header says `Status: held` with a one-line `Held-Reason:`, and it
stays in the repository, tested, and marked as held wherever it is offered
(the [style guide](../style.md#release-status) lists where). A new script
starts held, as `bin/new-script` writes it.

A script is held when an adversarial review, a reviewer who tries to make it
fail and not one who reads it to agree, can make it, with tools that work
correctly and input a user can supply:

1. delete, overwrite or push something it was not asked to, a dry run
   included;
2. run a value as a command, or pass it to another tool as an option: an
   argument, a file name, a file's contents or an environment variable that
   reaches a shell, `eval` or an interpreter as code, or another command as
   one of its options;
3. exit 0, or report success, "OK" or no findings, for a result it did not
   obtain.

A tool that exits 0 while printing wrong output is not such an input. The
scripts check the shape of what they read where that is cheap; a case that
needs a tool to lie is recorded as a note, and does not hold a script.

A held script moves to `Status: released` (the `Held-Reason:` line removed)
when a review of that script finds none of the three, in a pull request that
records the review. Any such finding is fixed, with a test, and the review
repeated before the status changes. The same pull request runs
`make gen-index`, so the script's category index lists it with the released
scripts, and takes the script out of `HELD_SCRIPTS` in
`tests/ci/test_repo_rules.py`, the reviewed list of held scripts that a
status in a header must match.

Commit messages follow
[Conventional Commits](https://www.conventionalcommits.org/); a commit hook
checks the first line.

| Type | Use for |
|---|---|
| `feat` | a new script, helper or option |
| `fix` | a bug fix |
| `docs` | documentation only |
| `style` | formatting with no change in behaviour |
| `refactor` | a change in structure with no change in behaviour |
| `perf` | a performance improvement |
| `test` | tests only |
| `build` | the build and `pyproject.toml` |
| `ci` | workflows and the commit-hook configuration |
| `chore` | anything else |
| `revert` | reverting an earlier commit |

Example: `feat(git): add stale-branch-report with a dry run`.
The body says why the change is made; the diff already shows what changed.

## Where next

- The [style guide](../style.md): the header, strict mode, the shared
  options and the report schema.
- The [architecture notes](../architecture.md) and the
  [threat model](../threat-model.md).
- The [maintainers' runbook](../maintainers.md): releases, issue triage and
  dependency updates.
- Think a script is missing? Open a "Script request" issue first, so its
  scope is agreed before you write it.
- The project's short
  [code of conduct](https://github.com/avitai/utilifex/blob/main/CODE_OF_CONDUCT.md)
  asks for respectful, precise discussion focused on the work; report a
  concern privately to <security@avitai.bio>.
- Contributions are released under the
  [MIT License](https://github.com/avitai/utilifex/blob/main/LICENSE).
