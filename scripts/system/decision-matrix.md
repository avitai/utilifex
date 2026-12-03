# `system`: third-party tools decision matrix

> The four scripts in this category are observability glue. This
> matrix picks the larger pieces of the systemd / cgroup / process
> ecosystem.

## Quick verdict

- **Use systemd timers over cron.** See the
  [automation category](../automation/recipes/crons-to-timers.md).
  Better logs (journalctl), better recovery (`Persistent=true`),
  better security (`ProtectSystem=`, `PrivateTmp=`).
- **Use cgroups v2 (unified hierarchy) for resource limits.** Most
  current distributions default to v2. Set `CPUWeight=` /
  `MemoryHigh=` / `MemoryMax=` in unit files; let systemd manage
  the cgroup tree.
- **Use [`systemd-cgtop`](https://www.freedesktop.org/software/systemd/man/latest/systemd-cgtop.html)
  for a live cgroup-resource view.** Ships with systemd; no extra
  install.
- **Use [`btop`](https://github.com/aristocratos/btop) or
  [`bottom`](https://github.com/ClementTsang/bottom)** as your
  interactive top-replacement. If you run `atop`, check your
  distribution's security advisories for it first: it often runs
  as root.
- **Use [`glances`](https://github.com/nicolargo/glances)** if you
  want a top-replacement with a built-in web UI / REST API. Cross-
  platform.
- **Use Podman Quadlets** to manage long-running containers as
  systemd units. Drop a `.container` file in
  `/etc/containers/systemd/`, `systemctl daemon-reload`, and
  Podman generates the matching `.service` unit. Cleaner than
  hand-rolled `systemd-run`.
- **Use [`ss`](https://man.archlinux.org/man/ss.8) over `netstat`.**
  Newer (kernel-direct via netlink), faster, broader output. Most
  scripts have moved to it; the alternative is covered in
  [networking](../networking/).

## Comparison

### Init / supervision systems (you almost certainly use systemd)

| Tool | Status | Notes |
|---|---|---|
| **systemd** | de facto standard | All major distros (Debian, Ubuntu, RHEL, Fedora, Arch, openSUSE). |
| **OpenRC** | active in Alpine, Gentoo | The scripts in this category assume systemd. |
| **runit / s6** | active in Void / Chimera | Niche; out of scope here. |

### cgroup tooling

| Tool | Replaces | Strengths | Weaknesses |
|---|---|---|---|
| **systemd unit settings** (`CPUWeight=`, `MemoryHigh=`, `MemoryMax=`) | manual cgroup writes | Declarative; survives reboots; integrates with PID 1 | Per-unit only |
| **`systemd-cgtop`** | manual `/sys/fs/cgroup` reads | Live top-style view; no install | No PSI-aware ordering |
| **`systemd-run --slice=…`** | manual cgroup creation | Spawns a one-shot transient unit in a slice | Per-invocation |
| **Pressure Stall Information** | guessing from CPU/RSS | True contention metric (some/full avg10/60/300) | Requires kernel ≥ 4.20 |
| **`cgroup-snapshot.sh`** (this) | hand-polling /sys/fs/cgroup | NDJSON timeseries; PSI included | Polling only: for rates, take diffs |

### Top replacements

| Tool | Best for | Caveats |
|---|---|---|
| **`btop`** | Beautiful TUI; one-binary; Linux/macOS/FreeBSD | C++ build for old hosts |
| **`bottom`** | Rust; cross-platform; tree view | Different keybindings vs htop |
| **`glances`** | Cross-platform; built-in web UI / REST API | Python deps |
| **`htop`** | Mature; ubiquitous; tree view | No async I/O view |
| **`atop`** | Process accounting sampled on a fixed interval | Often runs as root; check your distribution's advisories |
| **`iotop`** | I/O specifically | Often needs CAP_NET_ADMIN |

### Boot / journal / log

| Tool | Replaces | Strengths | Notes |
|---|---|---|---|
| **`systemd-analyze blame`** | n/a (the reference) | List units by activation time | Doesn't show critical path |
| **`systemd-analyze critical-chain`** | n/a | Time-critical chain through dependencies | Not a true critical path; finds local maxima |
| **`systemd-analyze plot`** | n/a | SVG timeline of boot | Useful as a one-off picture |
| **`journalctl --vacuum-{time,size}`** | manual log rotation | First-class journal cleanup | `journal-vacuum.sh` adds safety rails |
| **`logrotate`** | n/a | Pre-systemd-journal log rotation | Still relevant for app logs outside the journal |

### Container / quadlet bridge to systemd

| Tool | Status | Strengths | Weaknesses |
|---|---|---|---|
| **Podman Quadlets** (`.container` / `.kube` / `.pod`) | stable since Podman 4.4 | Declarative; rootless-friendly; integrates with systemd | Podman-specific |
| **systemd-nspawn** | stable | Native systemd container manager | Less ecosystem than Podman/Docker |

## When does a toolkit script overlap with the third-party tool?

| Toolkit script | Overlaps with | Difference |
|---|---|---|
| `boot-time-analyzer.py` | running `systemd-analyze` by hand | Aggregates the three commands into one JSON, with a `--slow-threshold` for trend monitoring. |
| `journal-vacuum.sh` | `journalctl --vacuum-*` directly | Adds free-space safety rails and bytes-freed reporting. |
| `cgroup-snapshot.sh` | `systemd-cgtop` | Samples, then emits; `cgtop` is interactive. Captures PSI; `cgtop` doesn't. |
| `unit-status-checker.py` | `systemctl is-active` in a shell loop | Reads 5 fields per unit, not just `is-active`, and emits a CI-consumable JSON. |

## What this toolkit does not replace

- **systemd itself.** The scripts *use* it. Don't reinvent unit management.
- **Manual unit-file editing.** The [automation/](../automation/)
  category has `systemd-timer-builder.py` for the schedule case;
  for everything else, write the unit file by hand.
- **Container orchestration.** Use Podman Quadlets, Kubernetes,
  Nomad as your scale dictates.

## Migration triggers

| If you're using… | …and you hit this pain | …switch to | Recipe |
|---|---|---|---|
| `top` / manual `ps` | "What's actually consuming RAM?" | `cgroup-snapshot.sh` | [`cgroup-resource-isolation.md`](recipes/cgroup-resource-isolation.md) |
| Hand-tuning logrotate for journal | "Disk fills randomly" | `journal-vacuum.sh` weekly | [`journal-rotation-policy.md`](recipes/journal-rotation-policy.md) |
| Eyeballing `systemctl status` after deploy | "A half-deployed unit ran for hours" | `unit-status-checker.py` in CI | - |
| `systemd-analyze blame` once a year | "Boot suddenly takes 90s" | `boot-time-analyzer.py` post-upgrade | [`boot-time-debug.md`](recipes/boot-time-debug.md) |
