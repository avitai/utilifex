# `automation`: guide

> Scheduling, fleet preflight, and "before you push the deploy
> button" sanity checks. The four scripts answer:
>
> *Are the crons quietly broken?*
> *Can this cron move to a systemd timer in 30 seconds?*
> *Is the host actually ready to take this deploy?*
> *Are all the Ansible hosts even reachable before the playbook runs?*

## What's in here

| Script | What it does |
|---|---|
| [`cron-doctor.sh`](cron-doctor.sh) (held) | Walk `/etc/crontab`, `/etc/cron.d/*`, `/var/spool/cron/crontabs/*` and `/var/spool/cron/*` and flag well-known antipatterns: every-minute schedules, an empty `MAILTO`, commands in `/tmp/`, relative-path commands, world-writable targets (the mode of a link's target), missing or non-executable commands, `>/dev/null 2>&1` swallowing errors. Fields split on spaces or tabs. Exit 1 for a finding at `--fail-on`, 2 when a crontab, cron directory or target's mode could not be read. |
| [`systemd-timer-builder.py`](systemd-timer-builder.py) | Read a TOML spec, emit a matching `.service` + `.timer` pair. Values are escaped for systemd (`%` doubled, Environment= quoted), `on_calendar` is checked with `systemd-analyze calendar`, and an existing unit is replaced only with `--overwrite`. Optional `--enable` runs `daemon-reload && enable --now`. User-mode by default; `--system` for root-installed units. |
| [`deploy-preflight.sh`](deploy-preflight.sh) (held) | Validate host fitness against a line-based spec (free disk per path, available RAM, required commands, writable directories, listening / closed TCP ports), on Linux and macOS. Exit 1 for a failed check, 2 for an invalid spec or a check that could not run. Schema-v1 JSON. |
| [`ansible-playbook-preflight.py`](ansible-playbook-preflight.py) | Parse an Ansible INI inventory (`[group:vars]`, `[group:children]`, `ansible_host`/`ansible_user`/`ansible_port`), SSH-ping every host in parallel, optionally `ansible-playbook --syntax-check` a playbook. JSON report with reachable / unreachable counts and one error per unreachable host; a `--limit` that selects no host is exit 2. |

Every script supports `--help`, `--version`, `--dry-run`,
`--json-report=PATH`, `--log-level=LEVEL`. See
[`docs/style.md`](../../docs/style.md#universal-cli-flags).

## Why these four (and not all the obvious tools)?

Left out on purpose: `resource-alerter`, `bulk-user-provision`, `justfile-template-generator`. The reasons:

- **Resource alerting** is monitoring's job, not automation's.
- **Bulk user provisioning** is too platform-specific (`useradd` vs
  `dscl` vs LDAP); a useful version would need a TOML schema and per-OS
  backend, not something to ship in 200 lines of bash.
- **`just`/`mise` template generation** is solved by the upstream
  templates; a script here would only wrap `just --init` with no value-add.

The four shipped here run on a stock Linux/macOS host, exercise the
`utilifex` schema-v1 contract, and answer the four questions above.

## Recommended adoption sequence

Commands on this page use the names `bin/install.sh` gives the
scripts, `utilifex-automation-<name>`, from a per-user install in
`~/.local/bin` (on your `PATH`). A timer that runs as root calls a
root-owned install instead, by full path, because root must never
run a clone, `.venv` or launcher that an ordinary user can write.
Set that install up once; root needs `uv` on its `PATH` for this
(`sudo uv --version` must work):

```bash
sudo git clone https://github.com/avitai/utilifex.git /opt/utilifex
cd /opt/utilifex && sudo uv sync --locked && sudo bin/install.sh --prefix /usr/local/bin
```

The clone is root-owned and lives in `/opt/utilifex`; the launchers
this writes into `/usr/local/bin` name that clone and its `.venv`.

1. **First, `deploy-preflight.sh` (held) in your release pipeline.** Land a
   `preflight.spec` in the repo with the things you wish you'd checked
   *last time you had an outage*. Run it before every deploy:

   ```bash
   # deploy-preflight.sh is held, not yet released (its --help says why)
   utilifex-automation-deploy-preflight --spec deploy/preflight.spec \
       --json-report=/tmp/preflight.json
   ```

2. **Next, `cron-doctor.sh` (held) on every cron-using host.** Schedule
   it as a daily system timer (built with
   `systemd-timer-builder.py`, `--system`) that writes the JSON report
   for your alerting to pick up:

   ```toml
   # cron-doctor.sh is held, not yet released (its --help says why)
   # daily-cron-audit.toml
   name = "cron-audit"
   description = "Daily cron-doctor audit"
   exec = "/usr/local/bin/utilifex-automation-cron-doctor --json-report=/var/log/cron-audit.json"
   on_calendar = "*-*-* 06:00:00"
   persistent = true
   ```

3. **Then migrate noisy crons to systemd timers.** For every
   `cron-doctor.sh` (held) warning that maps to a real job, run
   `utilifex-automation-systemd-timer-builder` with the equivalent spec, then remove
   the cron line. Recipe:
   [`crons-to-timers.md`](recipes/crons-to-timers.md).

4. **Then `ansible-playbook-preflight.py` in CI for every PR
   that touches an Ansible repo.** Catches dead hosts, broken
   playbooks, and missing role references *before* an apprentice
   triggers a no-op `ansible-playbook site.yml --check` run that
   fails halfway through. Recipe:
   [`ansible-fleet-bootstrap.md`](recipes/ansible-fleet-bootstrap.md).

## Universal flags & contracts

- `--json-report=PATH` writes a schema-v1 JSON report. Same shape as
  every other category.
- `--dry-run` prints what would be done without touching crons,
  systemd, hosts, or files.

## Universal escape hatches

- `utilifex-automation-cron-doctor --root /path/to/fixture` (held): test against a synthetic
  crontab tree without root.
- `utilifex-automation-systemd-timer-builder --output ~/.config/systemd/user/ --enable`:
  write + reload + enable in one go (user-mode, no sudo).
- A `port closed 25` line in a `utilifex-automation-deploy-preflight` (held)
  spec: a negative
  assertion ("postfix should NOT be listening here").
- `utilifex-automation-ansible-playbook-preflight --limit webservers,db1`: scope to a
  group, a host, or a comma-separated combination.

## See also

- [`decision-matrix.md`](decision-matrix.md): when to install Ansible
  vs `pyinfra` vs `just` vs `mise`; cron vs systemd timers vs Nomad.
- [`recipes/crons-to-timers.md`](recipes/crons-to-timers.md): migrate
  off cron without losing a job.
- [`recipes/ansible-fleet-bootstrap.md`](recipes/ansible-fleet-bootstrap.md):
  bootstrap a fresh Ansible fleet from inventory to first apply.
- [`recipes/zero-downtime-deploy.md`](recipes/zero-downtime-deploy.md):
  wire `deploy-preflight.sh` (held) into a real deploy gate.
