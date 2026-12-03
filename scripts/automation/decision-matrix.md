# `automation`: third-party tools decision matrix

> The four scripts in this category are glue, not orchestration.
> This matrix is for choosing the bigger tool that lives alongside
> them.

## Quick verdict

- **Use [`systemd` timers](https://www.freedesktop.org/software/systemd/man/systemd.timer.html)
  over cron on any modern Linux.** Better logs (journalctl), better
  recovery (`Persistent=true` catches missed runs after reboot),
  better security (`ProtectSystem=`, `PrivateTmp=`, etc.), better
  observability (`systemctl list-timers --all`). The only reason to
  stay on cron is portability to non-systemd hosts (Alpine without
  OpenRC-systemd-emulation, BSDs, macOS).
- **Use [`just`](https://github.com/casey/just)** as a `Makefile`
  replacement for project-local task runners. It's a Rust binary, has
  much better error messages, supports per-OS recipes, and ignores
  the `make` foot-guns (tabs vs spaces, implicit recipes,
  unintentionally-recursive `$@`).
- **Use [`mise`](https://mise.jdx.dev/) (formerly `rtx`)** to manage
  language versions across a polyglot team. It is an asdf-compatible
  version manager written in Rust that *also* runs tasks defined in
  `mise.toml`. Replaces `pyenv` + `nvm` + `rbenv` + `asdf` + a chunk
  of `make`.
- **Use Ansible** when you need agentless config management for
  >5 hosts. It's the boring, well-known choice. **Use
  [`pyinfra`](https://pyinfra.com/)** if your team is more
  Pythonic-imperative than Ansible-declarative; it runs faster on
  large fleets.
- **Use HashiCorp Nomad** instead of cron/systemd timers when you
  outgrow a single host and want scheduled jobs to run "somewhere
  in the cluster" with retry / failure handling.

## Comparison

### Schedulers

| Tool | Replaces | Strengths | Weaknesses |
|---|---|---|---|
| **cron / cronie** | nothing predates it | Universal; tiny config; "just works" | No structured logs; no recovery; weak security; opaque failures |
| **systemd timers** | cron on systemd hosts | journald logs; Persistent; sandboxing; calendar syntax; user-mode possible | Linux-only; verbose unit syntax (mitigated by `systemd-timer-builder.py`) |
| **fcron** | cron on non-systemd hosts | Catches missed runs without systemd; concurrent-instance prevention | Niche; small community |
| **anacron** | cron on laptops | Catches missed daily/weekly runs after sleep | Coarse granularity (no minute-level) |
| **HashiCorp Nomad** | cron at cluster scale | Scheduled jobs across N hosts; retry; resource-aware | Requires running a cluster |

### Config management & remote orchestration

| Tool | Replaces | Strengths | Weaknesses |
|---|---|---|---|
| **Ansible** | shell scripts run via SSH | Agentless; large module ecosystem; idempotent declarative | Slow on large fleets; YAML-tangle as playbooks grow |
| **`pyinfra`** | Ansible for Python-shop | Faster on large fleets; Python-as-config; same agentless model | Smaller module library; less documentation |
| **Salt** | Ansible at very large scale | Pub/sub model scales beyond Ansible; reactive triggers | Complex bootstrap; heavier mental model |
| **Chef / Puppet** | enterprise legacy | Long-term proven on large fleets | Both projects have shrinking communities |

### Local task running / version management

| Tool | Replaces | Strengths | Weaknesses |
|---|---|---|---|
| **`just`** | `make` for tasks | Rust binary; clear error messages; OS-conditional recipes | Yet another binary; no implicit "build" semantics |
| **`mise`** | `asdf` + `nvm` + `pyenv` | Fast (Rust); lock-files; tasks; per-dir env loading; asdf plugins compatible | Younger (renamed from `rtx`); some plugin maturity gaps |
| **`asdf`** | `nvm` + `pyenv` + `rbenv` | Universal version manager; mature plugins | Slow (shell wrappers); being eclipsed by `mise` |
| **`task` (go-task)** | `make` for tasks | YAML-based; cross-platform | YAML is divisive; less ergonomic than `just` for daily use |
| **`make`** | nothing predates it | Universal; on every Unix host | Tabs-vs-spaces; opaque variables; weak quoting |

## When does a toolkit script overlap with the third-party tool?

| Toolkit script | Overlaps with | Difference |
|---|---|---|
| `cron-doctor.sh` (held) | `cron` itself, vendor consoles | Adds **antipattern detection**: cron just runs the line; this script says why the line is wrong. |
| `systemd-timer-builder.py` | hand-writing two unit files | A 30-second TOML → unit translator; the resulting units are still vanilla systemd. |
| `deploy-preflight.sh` (held) | `ansible -m setup` against the host | Stand-alone bash, no Ansible required; one check per spec line; checks the host it runs on. |
| `ansible-playbook-preflight.py` | `ansible -m ping all` | Adds parallel SSH checks + JSON output + `--syntax-check` chaining. |

## What this toolkit does not replace

- **The orchestrator itself.** No config-management tool ships
  here: Ansible, pyinfra, Salt, Chef, Puppet are out of scope.
- **The runner itself.** No task-runner ships here: use `just`,
  `mise`, or `make`. These scripts run *under* whichever runner you
  chose.
- **The scheduler itself.** No cron replacement ships here; the
  toolkit ships a generator that spits out vanilla systemd units,
  which the user has full control over.

## Migration triggers

| If you're using… | …and you hit this pain | …switch to | Recipe |
|---|---|---|---|
| `crontab -e` on every host | "Did the cron actually run?" | systemd timers + `cron-doctor.sh` (held) | [`crons-to-timers.md`](recipes/crons-to-timers.md) |
| Hand-rolled bash deploy scripts | "Disk was not checked again" | `deploy-preflight.sh` (held) as a gate | [`zero-downtime-deploy.md`](recipes/zero-downtime-deploy.md) |
| `ansible all -m ping` in a loop | "It takes 3 minutes to know two hosts are down" | `ansible-playbook-preflight.py` | [`ansible-fleet-bootstrap.md`](recipes/ansible-fleet-bootstrap.md) |
| `make deploy` everywhere | "Tabs vs spaces again" | `just` | None (project-local; not in this category) |
