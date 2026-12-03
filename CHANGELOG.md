# Changelog

All notable changes to utilifex are tracked here.

This project follows the spirit of [Keep a Changelog](https://keepachangelog.com/)
and uses semantic versioning while its public interface (the scripts' options,
outputs, exit statuses and report fields, and the installed command names)
stabilizes.

## [Unreleased]

## [0.1.1] - 2026-12-03

### Added

- `UTILIFEX_JOB_CGROUP_ROOT` names the cgroup `utilifex-job` reads capped
  units from, in place of the user manager's
  (`/sys/fs/cgroup/user.slice/user-UID.slice/user@UID.service`): for a
  machine that mounts the cgroup filesystem elsewhere, and for tests that
  must see only the units they make. A value that is not a directory fails
  the job with 125.
- `utilifex-job status` reports what runs (label, kind, declared memory, age,
  current anonymous memory, unit), what waits and why (memory, with the need,
  the available memory and the shortfall; jobs that arrived first; or a lock
  and who holds it), who holds and waits for the two locks, the capped units
  the tool did not start, whether a measurement would start now, the most
  memory a new `run` would be admitted with, and whether memory limits are
  enforced. `--json` prints the same facts as one document with exact bytes,
  under `schema_version` 1. It takes no lock, writes nothing, does not create
  a missing state directory, and exits 0 whenever it produced its report.
- Each job records where it stands at the two locks, in `holders/` under the
  state directory, so `status` and a refused measurement name the holders; a
  record is believed only while its process runs with the recorded start time.

### Changed

- A refused measurement (exit 75) names what held the machine when its wait
  ran out: each job holding the lock by label, kind, declared memory and how
  long it has held it, and the capped units the tool did not start, which do
  not keep a measurement out. Its first line keeps its start ("the machine lock
  was still held after N s of waiting", "the intent lock was held for the whole
  N s") and replaces the general guess in parentheses that followed with the
  cause: running work or another measurement, a measurement waiting ahead,
  heavy work queued behind a running measurement, or no job of the tool holding
  the lock when the wait ran out. Further lines follow, each starting
  `utilifex-job:`, the last "see `utilifex-job status`".
- A heavy job waiting for memory prints sizes as `17.0G`, where it printed
  `17.0 GiB`, adds the shortfall, names the jobs that arrived first when it
  waits behind them, and prints again when the work it waits on, or the jobs
  ahead of it, change. A heavy job waiting at a lock keeps "waiting behind a
  quiet window" or "waiting for a quiet window to end" and adds the measurement
  that holds the lock. Each such line, and the line about unlisted job scopes,
  ends with "see `utilifex-job status`".
- A ticket in the admission queue holds its job's entry, and a job counts as
  waiting ahead only while its process runs with the recorded start time, not
  merely while some process has its id.

### Fixed

- `utilifex-job run` on Linux counts every memory-capped unit of the user's
  systemd manager when it decides whether a job fits, not only the jobs it
  started: a service a running job starts for itself with
  `systemd-run --user -p MemoryMax=...`, and the units of any other tool,
  each by its limit less the anonymous memory it holds. A unit's limit is the
  lower of `MemoryMax` and `MemoryHigh`, a unit nested in a capped slice
  counts once within the slice's limit, and a job's own scope counts once.
  A job that waits names each unit it waits on with its limit and the memory
  it holds. A cgroup file that cannot be read or parsed fails the job with
  125, naming the file. On macOS admission is unchanged.

## [0.1.0] - 2026-12-03

The first release. utilifex is a toolkit of fifty shell and Python
scripts for the jobs a Linux or macOS machine needs done, in thirteen
categories, each script written to one set of conventions, tested, and
installed as the command `utilifex-<category>-<name>`. Thirty-five scripts
are released and fifteen are held.

### Added

#### Scripts

The released scripts, by category, each with the purpose its header states:

- `automation`
  - `ansible-playbook-preflight.py`: SSH-ping every host in an Ansible
    inventory in parallel.
  - `systemd-timer-builder.py`: generate a systemd `.service` and `.timer`
    pair from a TOML spec.
- `backup`
  - `restore-drill.py`: pick N random snapshots, restore them to a
    temporary directory, checksum them and emit JSON.
- `database`
  - `dump-rotator.sh`: rotate database dump files by count and age.
  - `replication-lag-monitor.py`: alert when Postgres or MySQL replication
    lag exceeds a threshold.
  - `slow-query-extractor.py`: extract the top N slow queries from
    `pg_stat_statements`.
- `development`
  - `dep-checker.py`: verify that required commands match a spec file.
  - `gdb-attach.sh`: attach gdb to a running process for a backtrace.
  - `log-anomaly-watcher.py`: count error-pattern matches in journalctl or a
    log file and alert on a threshold.
  - `strace-summary.sh`: wrap `strace -c -f` and summarise the top system
    calls by time and by count.
- `docker`
  - `image-vuln-scan.sh`: scan a container image or directory for known
    vulnerabilities with trivy or grype.
  - `registry-cleanup.py`: prune old tags from a Docker Registry v2 or OCI
    registry through its HTTP API.
- `file-transfer`
  - `rsync-resumable.sh`: a resumable rsync copy with an exclude file,
    progress, a log and a JSON report.
  - `ultra-copy.sh`: copy a tree of many small files: tar the small ones in
    chunks, then copy with rclone.
- `git`
  - `nuke-merged-branches.sh`: delete local and remote branches that have
    been merged to the main branch.
  - `worktree-helper.sh`: create, list, clean and switch git worktrees.
- `monitoring`
  - `alert-rule-gen.py`: generate multi-window burn-rate SLO alert rules for
    Prometheus.
  - `alertmanager-silence.py`: create, list and expire Alertmanager silences
    through its v2 HTTP API.
  - `promtail-to-alloy.sh`: convert Promtail configurations to Grafana
    Alloy.
  - `promtool-test-runner.sh`: run `promtool test rules` across a directory
    tree.
- `networking`
  - `dns-health.sh`: query a name across several DNS resolvers and compare
    the answers.
  - `port-reachability.sh`: probe TCP ports in parallel, with timing.
- `performance`
  - `bench-regression-check.py`: fail CI on hyperfine benchmark regressions
    against a baseline.
  - `flamegraph-from-perf.sh`: capture perf samples and turn them into a
    flame graph SVG.
  - `hyperfine-runner.sh`: run hyperfine with CI-friendly defaults and a
    stable JSON output.
  - `memory-usage-tracker.sh`: poll `/proc/<pid>/status` and emit a
    memory-over-time JSON series.
- `security`
  - `permission-auditor.sh`: a read-only audit of file system permissions.
  - `secret-scan-pre-commit.sh`: scan a checkout for leaked secrets with
    gitleaks or trufflehog.
  - `sshd-config-auditor.sh`: audit the SSH server's configuration against a
    hardening allow-list.
- `system`
  - `boot-time-analyzer.py`: parse `systemd-analyze` output and show slow
    boot units.
  - `cgroup-snapshot.sh`: poll cgroup v2 metrics for one cgroup and emit an
    NDJSON series.
  - `journal-vacuum.sh`: vacuum archived systemd journal files and report
    the bytes freed.
  - `unit-status-checker.py`: verify that systemd units are in the expected
    state.
- `text-processing`
  - `csv-transform.py`: select, drop, rename, filter and cast columns in a
    CSV stream.
  - `structured-log-grep.py`: filter NDJSON and logfmt log streams by field.

#### Shared libraries

- `lib/bash/`, which every shell script sources: logging, the universal
  options and their parsing, a cleanup stack run on exit and on signals,
  dry-run execution, the JSON report writer, outputs written whole or not
  at all, NUL-safe file listing, host and remote-path checks, and GNU and
  BSD portability helpers. It requires bash 4.3 or later.
- `src/utilifex/`, the Python package the Python scripts build on: a Typer
  base that gives a script the same options, exit statuses and report as a
  shell one, the report builder, logging, file outputs, subprocess calls
  that honour a dry run, header reading, and HTTP redirects that keep
  credentials within their origin.

#### Tools

- `bin/install.sh` installs the released scripts as commands in
  `~/.local/bin` (`--prefix`, `--only`, `--list`, `--include-held`,
  `--dry-run`, `--uninstall`). Each command is a short launcher naming its
  script in the clone and, for a Python script, the clone's interpreter,
  and the installer checks that every command it wrote can start.
- `bin/new-script` generates a script, shell or Python, that already
  follows the conventions, with its header; a new script starts held.
- `bin/find-script` searches the scripts by category, tag, operating
  system, release status or free text.
- `bin/gen-index` generates the per-category indices from the script
  headers.
- `bin/check-deps` reports which of the commands each script names are
  installed, and `make setup-check` reports the development prerequisites
  a machine lacks, with the command that installs each.
- `bin/threat-model-check` checks every script for strict mode, the shared
  library, the universal-option calls and the required header fields.

#### `utilifex-job`

- `utilifex-job run` runs heavy work on a machine several independent
  processes share, and `utilifex-job measure --wait` runs a timing with the
  machine to itself. Only jobs started through the tool with the same state
  directory see each other.
- On Linux the memory a job declares is a hard limit, enforced by a systemd
  user scope that also stops every process the job started. macOS offers no
  memory limit for a process tree, so there the tool says the limit is not
  enforced.
- Every job leaves one line in a ledger with the most memory it held: the
  kernel's figure on Linux, a sampled lower bound on macOS. A job that does
  not state its memory is sized from its label's record.
- A heavy job starts only when its memory fits beside the running jobs and
  a reserve, and otherwise waits, in arrival order.
- The tool exits with the job's status, and keeps 75 for a measurement that
  could not get the machine in time, 125 for a failure of the tool itself
  and 137 for a job killed at its limit.

#### The package on PyPI

- `pip install utilifex`, or `uv tool install utilifex`, installs the
  Python support library and one command, `utilifex-job`, the same command
  `bin/install.sh` installs from a clone. It does not install the scripts
  or the shell library, which are installed from a clone with
  `bin/install.sh`.
- Each release is published to PyPI from its GitHub Release, after the
  whole of CI has passed on the released commit, by trusted publishing.

#### Conventions every script follows

- The universal options `-h`/`--help`, `--version`, `-n`/`--dry-run`,
  `--json-report=PATH` and `--log-level=LEVEL`, read anywhere before `--`.
- Exit status 0 when everything asked for was done and a check found
  nothing, 1 for a finding or a probed target that is down, 2 when the
  script could not do its job or only part of it, and 130 when interrupted.
- A JSON report in one schema, the same fields from shell and Python.
- A dry run creates, removes and rewrites nothing.
- A script that could not read or do something says so and exits non-zero;
  it never reports a result it did not obtain.

The [style guide](https://github.com/avitai/utilifex/blob/main/docs/style.md)
states each of them in full.

#### Platforms

- Linux and macOS; each script's header names the systems it runs on.
  The shell scripts need bash 4.3 or later, and the Python scripts Python
  3.11 or later.
- The tests run on Ubuntu with Python 3.11, 3.12, 3.13, 3.14 and 3.15, the
  shared shell library's tests on Alpine and Debian, and the Python and
  bats tests nightly on macOS when `main` has moved.

#### Documentation

- For each category, a guide, worked recipes and, for every category but
  `file-transfer`, a comparison of the tools in its area.
- Five end-to-end recipes that combine scripts from several categories.
- Per-category indices generated from the script headers, listing the
  released and the held scripts apart.
- The style guide, the architecture notes, the threat model, the
  contributor guide and the maintainers' runbook.

### Held, not yet released

A held script is in the repository and tested, but has a known fault that
input a user can supply can reach, named below and in its header. It says
so on the first line of its `--help` and once on every run, and
`bin/install.sh` installs it only when given `--include-held`.

- `automation/cron-doctor.sh` (audit crontabs): only the first word of a
  command is judged, so a missing or world-writable script run through an
  interpreter passes.
- `automation/deploy-preflight.sh` (check host fitness before a deploy):
  `cmd NAME` passes for a file on `PATH` that is not executable.
- `backup/offsite-sync.sh` (encrypted off-site mirror): rclone's
  `no_data_encryption` setting, in the config or the environment, leaves
  plain text behind a crypt remote that passes the check.
- `backup/preflight.sh` (check a backup destination): free space is misread
  on a filesystem whose name looks like a line of df output.
- `backup/snapshot.sh` (restic and borg snapshots with retention): restic
  retention selects snapshots by a path they include, so it can forget one
  that also covers another path.
- `database/migration-safety-checker.py` (lint PostgreSQL migrations):
  statements are matched by pattern, not parsed, so unsafe forms its README
  names pass.
- `docker/compose-lint.sh` (lint Dockerfiles and compose files): files are
  found by a few fixed names, so others such as `Dockerfile.prod` and
  `docker-compose.override.yml` are not checked.
- `docker/image-size-auditor.py` (audit an image's layers): common forms of
  the package commands it seeks, such as `npm ci`, are missed.
- `git/safe-rebase-onto-main.sh` (rebase onto main with a conflict
  forecast): on git older than 2.38 the forecast misses modify/delete and
  binary conflicts.
- `git/signed-commit-verifier.sh` (verify every commit in a range is
  signed): `--since` stops at the first older commit, so a commit behind a
  backdated one is not checked.
- `networking/firewall-auditor.sh` (audit an nftables ruleset against an
  allow-list): the iptables reader misreads options that take two values,
  such as `--tcp-flags`, and can report agreement that is not there.
- `networking/wireguard-peer-gen.py` (generate WireGuard configurations):
  `--overwrite` replaces a private key the help says is kept when names
  differ in case.
- `security/cert-expiry-monitor.sh` (certificate expiry): a certificate
  inside a PKCS#7 block is not judged when the bundle also holds a plain
  certificate.
- `text-processing/config-validator.sh` (validate JSON, YAML, TOML and XML
  files): duplicate keys in a mapping reached only through a YAML merge
  pass, and a symlinked file is skipped without a word.
- `text-processing/json-flatten.py` (flatten nested JSON to dotted paths):
  `--unflatten` keeps the last of a repeated key inside a value instead of
  refusing it.

[Unreleased]: https://github.com/avitai/utilifex/compare/v0.1.1...HEAD
[0.1.1]: https://github.com/avitai/utilifex/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/avitai/utilifex/releases/tag/v0.1.0
