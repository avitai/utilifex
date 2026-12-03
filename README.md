# utilifex

[![CI](https://github.com/avitai/utilifex/actions/workflows/ci.yml/badge.svg)](https://github.com/avitai/utilifex/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/license-MIT-blue.svg)](https://github.com/avitai/utilifex/blob/main/LICENSE)
[![Pre-commit](https://img.shields.io/badge/pre--commit-enabled-brightgreen?logo=pre-commit)](https://github.com/avitai/utilifex/blob/main/.pre-commit-config.yaml)
[![Conventional Commits](https://img.shields.io/badge/Conventional%20Commits-1.0.0-yellow.svg)](https://www.conventionalcommits.org)

Shell and Python scripts for the jobs a Linux or macOS machine needs done (backups, database checks, certificate, SSH and firewall audits, journal and disk cleanup, Git housekeeping), each with its tests and a guide to choosing and using it. It is for system administrators and developers who run servers or workstations and want scripts that check their input before they act, offer a dry run, and exit non-zero when they could not do their job.

[Documentation](https://github.com/avitai/utilifex/blob/main/docs/index.md) | [Recipes](https://github.com/avitai/utilifex/tree/main/docs/recipes) | [Style guide](https://github.com/avitai/utilifex/blob/main/docs/style.md) | [Changelog](https://github.com/avitai/utilifex/blob/main/CHANGELOG.md) | [Issues](https://github.com/avitai/utilifex/issues) | [Contributing](https://github.com/avitai/utilifex/blob/main/docs/development/contributing.md)

> **Status: before 1.0.** The scripts, their options and the installed command names can still change, and every such change is listed in `CHANGELOG.md` marked **Breaking** ([what you can rely on](https://github.com/avitai/utilifex/blob/main/docs/maintainers.md#compatibility-what-a-user-can-rely-on-before-10)). The [changelog](https://github.com/avitai/utilifex/blob/main/CHANGELOG.md) lists each release and what it ships. The scripts are installed from a clone; the package on PyPI, `utilifex`, holds the job tool and the Python support library only (see Install below).

**Every script carries a release status: of the fifty, thirty-five are released and fifteen are held.** A held script is not ready to rely on, for the reason its header gives: it stays in the repository, tested, says it is held whenever it runs, and the installer leaves it out unless asked; the [per-category indices](https://github.com/avitai/utilifex/tree/main/docs/per-category) list which is which, and why each held one is held.

## What it is

Fifty scripts in thirteen categories, written to one set of conventions and installed as commands named `utilifex-<category>-<name>`. Each category has its scripts, a guide and tests. Every category except `file-transfer` also has a comparison of the tools in its area and worked recipes.

| Category | Scripts for |
| --- | --- |
| `automation` | auditing cron, generating systemd timers, deployment and Ansible preflight checks |
| `backup` | restic and borg snapshots, preflight checks, restore drills, off-site copies |
| `database` | migration safety checks, replication lag, slow queries, dump rotation |
| `development` | dependency checks, log anomalies, `strace` and `gdb` wrappers |
| `docker` | Compose linting, image vulnerability scans, image size audits, registry cleanup |
| `file-transfer` | resumable `rsync` and large copies |
| `git` | branch cleanup, safe rebases, signed-commit checks, worktrees |
| `monitoring` | SLO burn-rate alert rules, Prometheus rule tests, Alertmanager silences, Promtail to Alloy |
| `networking` | port probes, DNS health, firewall drift, WireGuard configuration |
| `performance` | benchmark runs, regression checks, flame graphs, memory tracking |
| `security` | certificate expiry, `sshd` audits, secret scans, permission audits |
| `system` | boot-time analysis, journal cleanup, cgroup v2 and pressure snapshots, unit health |
| `text-processing` | configuration validation, CSV transforms, JSON flattening, NDJSON search |

Five end-to-end [recipes](https://github.com/avitai/utilifex/tree/main/docs/recipes) combine scripts from several categories: hardening a Debian VM, a single-host observability stack, a Postgres region migration, self-hosted Gitea with CI runners, and a disaster-recovery drill.

## Install

There are two ways in, and they install different things.

### The scripts: from a clone, with `bin/install.sh`

The 31 shell scripts need `bash` 4.3 or later. The 19 Python scripts need Python 3.11 or later and run in the clone's own environment, which `uv` builds from the lock. Some scripts need further tools (`rsync`, `restic`, `docker` and so on); `bin/check-deps` reports which of the commands each script names are installed.

```bash
git clone https://github.com/avitai/utilifex.git
cd utilifex
uv sync --locked            # the Python scripts' environment, into .venv
bin/install.sh              # installs the released scripts as commands in ~/.local/bin
```

Each installed command is a short launcher that names its script in the clone, and for a Python script the clone's interpreter, `.venv/bin/python`, so a command runs from any shell with no environment activated and the clone stays the one copy. `bin/install.sh` installs the released scripts only, builds the environment in the clone's `.venv` if it is missing (whatever `UV_PROJECT_ENVIRONMENT` says), and checks that every command it wrote can start before it reports success. Run it again after moving the clone. It takes:

| Option | Effect |
| --- | --- |
| `--prefix DIR` | install into `DIR` in place of `~/.local/bin` |
| `--only=git,docker` | install these categories only |
| `--list` | print what would be installed, each script with its status, and change nothing |
| `--include-held` | install the held scripts too |
| `--dry-run` | print each action without performing it, and change nothing |
| `--uninstall` | remove the launchers it wrote |

`~/.local/bin` has to be on your `PATH`.

Each script's header gives its status: `released`, or `held` with the reason it is not ready to rely on. A held script stays in the repository, tested, and is marked wherever it appears: its `--help` and every run say it is held, `bin/install.sh` installs it only with `--include-held`, and its category index lists it under "Held, not yet released". Which scripts are released and which are held, each held one with its reason, is in the [per-category indices](https://github.com/avitai/utilifex/tree/main/docs/per-category), generated from the headers; `bin/find-script --status held` lists the held ones (the Python tools under `bin/` run under the clone's interpreter, so they work from the clone once `uv sync --locked` has made it). See the [style guide](https://github.com/avitai/utilifex/blob/main/docs/style.md#release-status).

### The job tool and the support library: from PyPI

```bash
pip install utilifex          # into the active Python environment
uv tool install utilifex      # or as a tool of its own, on PATH
utilifex-job --version
```

This installs the Python package `utilifex`, the support library the Python scripts build on (`utilifex.cli`, `utilifex.report` and the other helpers), and one command, `utilifex-job` (see [Sharing one machine](https://github.com/avitai/utilifex/blob/main/README.md#sharing-one-machine)); it needs Python 3.11 or later. It does not install the fifty scripts or the shell library under `lib/bash/`: those are installed from a clone as above, whose `bin/install.sh` also installs `utilifex-job`, as a launcher for the same command.

## Quick start

Every script answers `--help`. Run a shell script from the clone or by its installed name; run a Python script by its installed name, or from the clone with `uv run --no-sync`:

```bash
./scripts/git/nuke-merged-branches.sh --help
utilifex-git-nuke-merged-branches --base main --dry-run
```

Find a script by what it does, and see what a category holds:

```bash
utilifex-find-script --category backup
bin/install.sh --list --only=backup
```

### Sharing one machine

`utilifex-job` runs a command on a machine that several independent processes share, such as
coding agents working in different repositories. It is installed either way above: by
`pip install utilifex`, or from a clone by `bin/install.sh`, whose launcher runs `bin/job`.

```bash
utilifex-job run --memory 6G myrepo -- uv run pytest          # heavy work
utilifex-job measure --wait 600 myrepo -- python bench.py     # a timing, with the machine to itself
```

Heavy jobs run beside each other. A measurement waits until no heavy job started through
`utilifex-job` with the same state directory is running, and new heavy work started that way
queues behind it; a process started any other way is not seen. The memory a job declares is a hard limit on Linux, where a systemd user scope
enforces it and stops every process the job started. macOS offers no memory limit for a process
tree, so there the tool says the limit is not enforced.

Every job leaves one line in `jobs.jsonl` in the tool's state directory: what it declared, how it
ended, and the most memory it held. On Linux that peak is the kernel's figure for the whole job.
On macOS it is the largest sum that sampling saw over the job's processes, a lower bound, and is
marked `sampled`. The state directory is `$UTILIFEX_JOB_STATE_DIR` when that is set, otherwise
`$XDG_STATE_HOME/utilifex/job`, with `~/.local/state` standing in for an unset `XDG_STATE_HOME`.

A job states its memory the first time. After that `--memory` can be left out, and the job is
given 1.15 times the largest peak its label has on record, or 1.2 times a limit it met. The
Kubernetes Vertical Pod Autoscaler's recommender uses the same figures by default: a
`recommendation-margin-fraction` of 0.15 ("Fraction of usage added as the safety margin to the
recommended request") and an `oom-bump-up-ratio` of 1.2 ("Default memory bump up ratio when OOM
occurs"), per its [flags reference](https://github.com/kubernetes/autoscaler/blob/master/vertical-pod-autoscaler/docs/flags.md).
A peak recorded at its limit counts as a limit met, since the job would have used more.

A heavy job starts only when its memory fits beside the work already running: its request, plus
what each piece of running capped work may still grow into (its limit less the memory it holds),
plus a reserve, must be no more than the memory the system reports as available. On Linux the
running capped work is every unit of the user's systemd manager with a memory limit
(`MemoryMax` or `MemoryHigh`), whoever started it: the tool's own jobs, a service a job starts
for itself with `systemd-run --user -p MemoryMax=...`, and the units of any other tool. A unit
nested in a capped slice counts once, within the slice's limit. The units are read from the user
manager's cgroup, `/sys/fs/cgroup/user.slice/user-UID.slice/user@UID.service`;
`UTILIFEX_JOB_CGROUP_ROOT` names another directory, for a machine that mounts the cgroup
filesystem elsewhere or a test that must see only the units it makes, and a value that is not a
directory fails the job with 125. On macOS, which has no such
limits, it is the jobs the tool started, each at the memory it declared. A job that does not fit
waits, names the running work it is waiting on with each limit and the memory each holds, and is
tried again as memory moves. Jobs are admitted in the order they arrived. The reserve is a tenth
of the machine's memory, the minimum `earlyoom` keeps available by default ("set available memory
minimum to PERCENT of total (default 10 %)", [earlyoom's README](https://github.com/rfjakob/earlyoom));
`UTILIFEX_JOB_RESERVE=8G` states another. A job that could never fit is refused.

`utilifex-job status` says what runs, what waits and why, who holds the two locks, how much
memory a new `run` would be admitted with now, and whether memory limits are enforced. It takes
no lock and writes nothing, so it is safe to run while a measurement holds the machine, and it
does not create a missing state directory. It exits 0 whenever it produced its report, busy
machine or not, and 125 when the tool itself fails.

```text
utilifex-job status at 2026-12-03T20:25:35Z
state directory: /home/me/.local/state/utilifex/job
quiet: no, the machine lock is held by 1 job; a measurement waits ahead
admits now: nothing until 1 waiting job starts
limits enforced: yes (cgroup v2, systemd user manager)
memory: 60.5G total, 30.0G available, 6.0G reserve, 6.9G unclaimed by running capped work

RUNNING
LABEL   KIND     PID  DECLARED      AGE  ANON
myrepo  run   476007      6.0G  0:12:43  2.1G
  unit: utilifexjob-myrepo-20261203T120310-476007.scope

WAITING, in arrival order
LABEL  KIND        PID  DECLARED   WAITED
bench  measure  476008      2.0G  0:00:40
  for the machine lock, exclusive: held by myrepo (run, shared)
other  run      476009     40.0G  0:00:40
  for memory: needs 53.0G, 30.0G available, 23.0G short

LOCKS
LOCK     STATE    MODE       JOB
intent   held     exclusive  bench (measure, pid 476008, 0:00:40)
machine  held     shared     myrepo (run, pid 476007, 0:12:43)
machine  waiting  exclusive  bench (measure, pid 476008, 0:00:40)

CAPPED UNITS THE TOOL DID NOT START
UNIT          CAP  ANON  UNCLAIMED
svc.service  4.0G  1.0G       3.0G

Lock holders are what the tool's own jobs record:
a lock file taken by any other process is not shown.
```

`quiet` says whether a measurement would start now. A running job's `ANON` is its scope's
anonymous memory on Linux; elsewhere it is the summed resident memory of its processes, marked
`*` as sampled, and there are no units to list. The unit is the handle for
`systemctl --user stop`. A waiting job waits for `memory` (first in line, with what it needs,
what is available and the shortfall), for `earlier_jobs` (jobs that arrived first, named), or for
a `lock` (which one, in which mode, and who holds it), as Slurm's `squeue` gives each pending job
one reason. `flock(2)` does not say who holds a lock, so each job records where it stands at the
two locks in the state directory, and `status` names a holder only while its process runs; a
lock taken by a process the tool did not start is not seen.

`utilifex-job status --json` prints one JSON document with the same facts in exact bytes and
whole seconds. Every object has all its keys, `null` where one does not apply:

| Key | Holds |
| --- | --- |
| `schema_version` | `1`; it changes when a key changes meaning or goes |
| `generated_at`, `state_directory` | when (UTC) and from where the report was read |
| `quiet` | whether a measurement would start now |
| `admissible_bytes` | the most memory a new `run` would be admitted with now; 0 while jobs wait |
| `limits_enforced`, `enforcement` | whether declared memory is a hard limit here, and why |
| `memory` | `total_bytes`, `available_bytes`, `reserve_bytes`, `unclaimed_bytes` |
| `running` | each running job: `pid`, `label`, `kind`, `memory_bytes`, `age_seconds`, `anon_bytes`, `anon_kind` (`kernel` or `sampled`), `unit` |
| `waiting` | each waiting job in arrival order: `pid`, `label`, `kind`, `memory_bytes`, `waited_seconds`, `waits_for` (`memory`, `earlier_jobs` or `lock`), `reason`, `need_bytes`, `available_bytes`, `shortfall_bytes`, `ahead`, `lock`, `mode`, `held_by` |
| `locks` | `intent` and `machine`, each with `held` and `waiting`: `pid`, `label`, `kind`, `memory_bytes`, `mode`, `age_seconds` |
| `units` | each capped unit the tool did not start: `unit`, `cap_bytes`, `anon_bytes`, `unclaimed_bytes`; `null` where the system has none to read |
| `stray_scopes` | job scopes listed with no live job of the tool; `null` where no unit is listed |

A waiting or refused job says why in the same terms, and ends with "see `utilifex-job status`".
A heavy job that waits for memory prints its need, what is available, the shortfall and the
capped work it waits on, and prints again only when that work, or the jobs ahead of it, change.
A heavy job that waits at a lock names the measurement that holds it. A refused measurement
names what held the machine when its wait ran out:

```text
utilifex-job: not quiet: the machine lock was still held after 60 s of waiting, by running work, 1 job of this tool:
utilifex-job:   gate: run, 6.0G declared, shared hold for 0:04:10
utilifex-job:   svc.service: a capped unit the tool did not start, cap 4.0G, anon 1.0G; it holds no lock and keeps no measurement out
utilifex-job: see `utilifex-job status`
```

The first line names one of four causes: running work, or another measurement, holds the
machine lock; a measurement waiting ahead holds the intent lock ("by the measurement first,
which waits ahead of this one for the machine"); only heavy work queued behind a running
measurement holds it ("by heavy work queued behind the running measurement window, which has not
started"); or "no job of this tool held it when the wait ran out: it passed between short jobs
throughout the wait, or a process the tool did not start holds it". A capped unit the tool did
not start is named but does not keep a measurement out: desktop sessions run long-lived capped
services (KDE's file indexer runs with `MemoryHigh=25%`), which would refuse every measurement.

The tool exits with the job's status. It reserves 75 for a measurement that could not get the
machine, 125 for a failure of the tool itself, 137 for a job killed at its limit, and 130 for an
interruption before a job started.

### What every script shares

The conventions live in [`lib/bash/`](https://github.com/avitai/utilifex/tree/main/lib/bash) and [`src/utilifex/`](https://github.com/avitai/utilifex/tree/main/src/utilifex), and `bin/new-script` generates a script that already follows them.

- `-h` or `--help`, `--version`, `-n` or `--dry-run`, `--log-level=DEBUG|INFO|WARN|ERROR`.
- `--json-report=PATH` writes a report with the fields `schema_version`, `name`, `category`, `version`, `started_at`, `ended_at`, `duration_seconds`, `exit_code`, `status`, `host`, `os`, `user`, `log_file`, `params`, `counts`, `errors` and `warnings`. Shell and Python scripts write the same fields, and a test checks that they do.
- Shell scripts start with `#!/usr/bin/env bash` and `set -Eeuo pipefail`, and clean up on interrupt.
- Settings come from `UTILIFEX_*` environment variables, for example `UTILIFEX_LOG_LEVEL`.

## How it is tested

- Every pull request runs the `bats` tests on Ubuntu and the shared shell library's `bats` tests on Alpine and Debian. The Python tests run under `pytest` on Python 3.11, 3.12, 3.13, 3.14 and 3.15, with a coverage floor of 80% over `src/utilifex/` and the Python scripts under `scripts/` together. A nightly run repeats the tests on macOS when `main` has moved.
- A test installs every script and runs each installed command from a shell whose environment holds only `PATH` and `HOME`.
- Each script has its own tests under [`tests/scripts/`](https://github.com/avitai/utilifex/tree/main/tests/scripts). `make test` and continuous integration run all of them. Run `make setup-check` first: it reports what a development machine lacks and how to install it. A test never skips for want of a tool; a test run that lacks one stops before its first test, naming each one missing and the command that installs it.
- Commit hooks run `shellcheck`, `shfmt`, `ruff`, `pyright` in strict mode, `bandit`, `gitleaks`, `detect-secrets`, docstring coverage, Markdown and YAML linting, and a Conventional Commits check on the commit message.

## Contributing

See the [contributor guide](https://github.com/avitai/utilifex/blob/main/docs/development/contributing.md). How dependencies are updated, and what stays stable between versions before 1.0, is in the [maintainers' runbook](https://github.com/avitai/utilifex/blob/main/docs/maintainers.md).

## Security

Report a vulnerability as described in [`SECURITY.md`](https://github.com/avitai/utilifex/blob/main/SECURITY.md). The [threat model](https://github.com/avitai/utilifex/blob/main/docs/threat-model.md) says what the scripts assume and what they enforce.

## License

[MIT License](https://github.com/avitai/utilifex/blob/main/LICENSE).
