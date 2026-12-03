# Threat model

This page says what `utilifex` does and does **not** protect against. It
matters most for the `scripts/security/` category.

Each claim below is marked:

- **Enforced**: checked mechanically by a CI job or a commit hook, named in
  the claim. A regression fails the check.
- **Assumed**: a trust boundary or operating rule that no check proves.

## Scope

`utilifex` is a toolkit of executable scripts and helpers. Each script runs
as the user who starts it, with that user's filesystem and network
permissions. No script calls `sudo` or otherwise raises its own privileges,
but some do their whole job only when run as root: `cron-doctor.sh` (held) reads
other users' crontabs only as root, and `firewall-auditor.sh` (held) needs root or
`NET_ADMIN` to read the live ruleset. Several recipes run commands with `sudo`.
`utilifex` holds no secrets and runs no service of its own;
`systemd-timer-builder.py --enable` installs and starts the timer units it
is asked to write.

## Trust boundaries

`utilifex` trusts:

- **The local user account.** Scripts run under it. If the account is
  compromised, nothing here protects you. *(Assumed: environmental.)*
- **The commands the scripts call.** Tools such as `rsync`, `rclone` and
  `restic`, installed by the host's package manager, are trusted to behave
  as their upstream documentation says. Nothing verifies them at run time.
  *(Assumed: environmental.)*
- **The repository's own integrity.** The scripts are installed from a
  clone at a release tag, whose history `git` verifies. The package on
  PyPI, `utilifex`, holds the job tool and the Python support library
  (its source distribution also carries `lib/bash`), never the scripts;
  CI uploads it by trusted publishing, with no stored token.
  *(Assumed: environmental.)*

`utilifex` does **not** trust:

- **Command-line arguments.** Scripts hand arguments to the tools they call
  as separate words, not through a shell. No Python script passes
  `shell=True`, and the only `eval` in the shell code runs the cleanup
  commands a script registers for itself (`lib/bash/traps.sh`).
  *(Enforced in part: for Python, ruff's `S602` rule reports
  `shell=True`; for shell, `shellcheck` reports unquoted command
  substitution (SC2046) and `eval` of an array (SC2294). `shellcheck` runs
  with `--severity=warning`, which hides note-level checks such as SC2086,
  an unquoted variable, so that case rests on review. These run as
  [commit hooks](https://github.com/avitai/utilifex/blob/main/.pre-commit-config.yaml),
  and the `gates` job in
  [`ci.yml`](https://github.com/avitai/utilifex/blob/main/.github/workflows/ci.yml)
  runs the hooks on every pull request.)*
- **Remote paths the user passes in.** Scripts that accept `host:path`
  (file-transfer, backup) cannot vouch for the remote side; SSH keys and
  known hosts are the user's responsibility. *(Assumed: contractual.)*
- **Directories other users can write to.** Shell and Python scripts write
  their logs to `$LOG_DIR`, by default `$XDG_STATE_HOME/utilifex/logs`
  (`~/.local/state/utilifex/logs` when `XDG_STATE_HOME` is unset or not
  absolute); `UTILIFEX_LOG_FILE` names the file for both. A log that cannot
  be written leaves the script logging to the console only. `ultra-copy.sh` keeps its
  cache under `${XDG_CACHE_HOME:-$HOME/.cache}/utilifex/ultra-copy/`. If any of these directories
  is writable by other users, its contents cannot be trusted.
  *(Assumed: operational.)*

## What `utilifex` protects against

- **Accidental destructive operations.** Every script accepts `--dry-run`;
  shell scripts install handlers that run their registered cleanup on
  `INT` and `TERM`, and scripts write a timestamped log.
  *(Enforced, by text search:
  [`bin/threat-model-check`](https://github.com/avitai/utilifex/blob/main/bin/threat-model-check)
  checks that each shell script starts with `#!/usr/bin/env bash`, contains
  `set -Eeuo pipefail`, sources `lib/bash/` and calls `args_parse_common`,
  `log_init` and `trap_init`, and that each Python script starts with
  `#!/usr/bin/env python3`, imports from `utilifex.cli` and calls
  `prepare_context` and `finalize_report`. Every script must also carry the
  `Purpose`, `Tags` and `OS` header fields. No script is exempted from any
  of these checks. The check runs in
  [`threat-model-check.yml`](https://github.com/avitai/utilifex/blob/main/.github/workflows/threat-model-check.yml)
  on pull requests and on pushes to `main`.)*
  Whether a script's own work honours `--dry-run` is not checked
  mechanically. *(Assumed: each script's code and tests.)*
- **Missing commands.** `bin/check-deps` reports which commands a script
  names in its header are not installed, before the script is run. It does
  not compare versions, so a breaking upstream release goes unnoticed.
  *(Assumed: the user runs it.)*
- **Known vulnerabilities in Python dependencies.** The Python packages
  pinned in `uv.lock` are audited with `pip-audit`. This does not cover the
  system commands the scripts call. *(Enforced: the `gates` job in
  [`ci.yml`](https://github.com/avitai/utilifex/blob/main/.github/workflows/ci.yml),
  on every pull request and daily.)*
- **Vulnerable dependencies added by a pull request.** A pull request that
  adds a dependency with an advisory of high severity or worse is blocked.
  *(Enforced:
  [`dependency-review.yml`](https://github.com/avitai/utilifex/blob/main/.github/workflows/dependency-review.yml)
  with `fail-on-severity: high`.)*
- **Tampering on the CI runner.** StepSecurity Harden-Runner, in
  `egress-policy: audit` mode, is the first step of the `test-bash` and
  `test-python-tools` jobs in `ci.yml` (on Linux runners) and of the jobs in
  `changelog-required.yml`, `codeql.yml`, `dependency-review.yml`,
  `threat-model-check.yml` and `zizmor.yml`. In audit mode it records
  outbound network traffic and blocks nothing. It does not run in `ci.yml`'s
  `already_tested`, `test-bash-containers` and `required` jobs, in
  `macos.yml`'s `main_moved` job, or in the `gates` job, which calls the
  reusable workflow
  [`python-gates.yml`](https://github.com/avitai/substrax/blob/v0.1.43/.github/workflows/python-gates.yml)
  and runs the jobs that workflow defines. *(Enforced, for the jobs named:
  the workflows under
  [`.github/workflows/`](https://github.com/avitai/utilifex/tree/main/.github/workflows).)*
- **Workflow injection** (`${{ github.event.* }}` interpolated into a
  shell). Every workflow under `.github/workflows/` is analysed for
  template injection and other known workflow weaknesses.
  *(Enforced:
  [`zizmor.yml`](https://github.com/avitai/utilifex/blob/main/.github/workflows/zizmor.yml)
  on pull requests and on pushes to `main`; findings appear in the
  repository's Security tab.)*
- **Common shell mistakes.** `set -Eeuo pipefail` stops a script at a
  failed command, a failed stage of a pipeline or an unset variable.
  *(Enforced: `bin/threat-model-check` checks every shell script for
  `set -Eeuo pipefail`. `shellcheck`, `ruff` and `bandit` run as
  commit hooks and in the `gates` job.)*

## What `utilifex` does **not** protect against

- **Compromised systems.** `scripts/security/sshd-config-auditor.sh`
  audits a configuration; it cannot detect a rootkit already in place.
  *(Assumed: environmental.)*
- **Operator error past the warnings.** `--dry-run` is opt-in. Run without
  it, a script does what it was asked. *(Assumed: operational.)*
- **Compliance frameworks.** Nothing here maps to SOC 2, ISO 27001,
  FedRAMP or similar. The scripts can be useful inputs to a compliance
  program, but `utilifex` is not a compliance product.
  *(Assumed: out of scope.)*
- **Secrets management.** Scripts that need a secret take it from the
  environment or from a file the user names (for example restic's
  `RESTIC_PASSWORD_FILE`, or `REGISTRY_TOKEN` for `registry-cleanup.py`).
  They do not store or manage secrets; pair them with `age`, `sops` or a
  vault. *(Assumed: out of scope.)*
- **Network-level attacks.** No script changes firewall rules:
  `firewall-auditor.sh` (held) reads the live ruleset and reports drift. The
  scripts audit and generate configuration; they do not enforce it.
  *(Assumed: out of scope.)*

## Enforcement summary

| Claim | Enforced by |
|---|---|
| Strict mode, library sourcing and universal-flag calls in every script (by text search) | `bin/threat-model-check`, in `threat-model-check.yml` (pull requests and pushes to `main`) |
| No `shell=True` in Python | ruff `S602` (commit hook, run in CI by the `gates` job) |
| No unquoted command substitution or `eval` of an array in shell | `shellcheck --severity=warning` (commit hook, run in CI by the `gates` job) |
| Known vulnerabilities in the locked Python packages | `pip-audit` in the `gates` job (pull requests and daily) |
| Workflow injection | zizmor (pull requests and pushes to `main`) |
| No new dependency with a high-severity advisory | Dependency Review (pull requests) |
| Runner egress auditing | Harden-Runner (the jobs listed above) |
| Commit hygiene | `shellcheck`, `shfmt`, `ruff`, `pyright`, `bandit`, `gitleaks`, `detect-secrets` (commit hooks) |

## Reporting a vulnerability

See [`SECURITY.md`](https://github.com/avitai/utilifex/blob/main/SECURITY.md):
reports go privately by e-mail to <security@avitai.bio>, and the file says
what to include and which areas are in scope.
