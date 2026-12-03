# Dependencies

## Commands the scripts use

Each script names the commands it needs in its header, under
`Deps-Required` and `Deps-Optional`. `bin/check-deps` (run it as
`make check-deps`, or as `utilifex-check-deps` once installed) reads those
headers and reports, for each command, whether it is on `PATH`. It does not
check versions. Give it a script to report on that one alone:

```text
$ utilifex-check-deps file-transfer/ultra-copy.sh
[file-transfer/ultra-copy.sh]
    ok       rclone               (required)
    ok       tar                  (required)
    ok       python3              (required)
    ok       ninja                (optional)
    ok       parallel             (optional)
    MISSING  pv                   (optional)
```

It exits 1 when a required command is missing, unless given
`--no-fail-on-missing`, and `--json` prints the same data as JSON. The data
is also importable: `utilifex.deps.entries()` lists the commands and
`utilifex.deps.missing_required()` the required ones that are missing.

The commands named in the script headers, by category (the `dep` values of
`utilifex-check-deps --json --no-fail-on-missing`, grouped by the script's
directory):

| Category | Commands |
|---|---|
| automation | ssh, ansible-playbook, crontab, df, ss, netstat, vm_stat, systemctl, systemd-analyze |
| backup | rclone, restic, borg, df |
| database | psql, mysql |
| development | gdb, timeout, journalctl, strace |
| docker | jq, hadolint, docker, docker-compose, trivy, grype, timeout, gtimeout |
| file-transfer | rsync, rclone, tar, python3, ninja, parallel, pv |
| git | git |
| monitoring | promtool, alloy |
| networking | dig, python3, nft, iptables-nft, timeout, nc, wg |
| performance | perf, inferno-flamegraph, inferno-collapse-perf, flamegraph.pl, stackcollapse-perf.pl, hyperfine, awk |
| security | openssl, timeout, gtimeout, python3, gitleaks, trufflehog, sshd, ssh-keygen |
| system | systemd-analyze, awk, journalctl, df, systemctl |
| text-processing | find, sort, xmllint |

There is no need to install everything up front: install a category's
commands when you start using it.

## Development prerequisites

Developing and testing `utilifex` needs more than a script does. The tools
the test suite needs beyond the Python lock are one list,
`DEVELOPMENT_PREREQUISITES` in `src/utilifex/deps.py`, whose packages CI's
install steps name (a test holds them equal) and which `make setup-check`
checks: it prints, for each one this
machine lacks or has too old a version of, the command that installs it
(`apt-get` on Debian and Ubuntu, `brew` on macOS, `apk` on Alpine). See the
[contributing guide](development/contributing.md#prerequisites).

## Base commands

These commands are not named in any header: every supported system has them, as GNU
coreutils, findutils, grep, sed and awk on Linux and the BSD userland on macOS, and the
scripts use only the options both accept. `tests/ci/test_dependency_headers.py` reads this
list: every other command a script runs must be in its `Deps-Required` or `Deps-Optional`.

`awk`, `basename`, `cat`, `chmod`, `cp`, `cut`, `date`, `dirname`, `env`, `find`, `grep`,
`head`, `id`, `ln`, `ls`, `mkdir`, `mkfifo`, `mktemp`, `mv`, `od`, `readlink`, `rm`, `rmdir`,
`sed`, `sleep`, `sort`, `stat`, `tail`, `tee`, `touch`, `tr`, `uname`, `wc`, `xargs`.

The shell scripts also need bash itself, below.

## Bash

The shell helpers need **bash 4.3 or newer**. They use:

- `local -n` name references (bash 4.3), in `lib/bash/json.sh` and
  `lib/bash/files.sh`;
- `${var^^}` and `${var,,}` case conversion (bash 4.0), in `lib/bash/log.sh`
  and `lib/bash/args.sh`.

`lib/bash/portable.sh`, which every script sources first, refuses an older
bash with one message naming the version needed, and exit status 2.
macOS's stock `/bin/bash` is 3.2 and is not supported. On macOS, install
bash from Homebrew and put it ahead of `/bin` on `PATH`:

```bash
brew install bash
echo 'export PATH="$(brew --prefix)/bin:$PATH"' >> ~/.zshrc
```

The macOS jobs in CI install bash from Homebrew; the Linux jobs use the
distribution's bash.

## Python

- **Python 3.11 or newer**; CI tests 3.11, 3.12, 3.13, 3.14 and 3.15. The code uses
  `datetime.UTC` (added in 3.11), `X | Y` union types, and
  `dataclass(slots=True, kw_only=True)`.
- `uv` is the supported installer. There is no `requirements.txt`.
- The package itself depends on `typer`, `click`, `psutil` and `pyyaml`. It imports
  `click` directly, so it declares it rather than relying on `typer` to bring it. `pyyaml` is
  there for `config-validator.sh` (held), a shell script that reads YAML through
  `src/utilifex/config_check.py` under the clone's interpreter, `.venv/bin/python`,
  as `bin/install.sh` runs a Python script: `uv sync --locked` gives it the library.

Install the package and the development tools from the lock into a
project-local environment:

```bash
uv sync --locked --extra dev --extra docs
```

The `dev` extra holds `ruff`, `pyright`, `pytest`, `pytest-cov`, `pytest-timeout`,
`interrogate`, `bandit`, `pre-commit`, `shellcheck-py` and `deptry`; the `docs` extra
holds `mkdocs-material`.

Every module a file imports is the standard library, this package, or a
dependency declared for where that file runs: `src/` and `scripts/` the
runtime dependencies, which the `deptry` commit hook checks; the tools under
`bin/` the runtime dependencies too, and `tests/` those and the `dev` extra,
which `tests/ci/test_declared_imports.py` checks.

## Commit hook dependencies

`pre-commit` installs most hooks itself. Two need more:

- `markdownlint-fix` runs on Node.js; the configuration pins Node.js
  22.21.1 for it.
- `gitleaks` is built with Go. `make lint` skips it (the Makefile sets
  `SKIP_HOOKS=gitleaks`); `make lint-strict` runs every hook, gitleaks
  included.

To skip a hook in a single run, name its id in `SKIP`, for example
`SKIP=markdownlint-fix pre-commit run --all-files`.
