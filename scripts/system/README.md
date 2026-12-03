# `system`: guide

> systemd, cgroups v2, journal, unit healthchecks. The four shipped
> here answer:
>
> *Why is boot slow?*
> *Is the journal eating the disk?*
> *Is this service / cgroup actually consuming what it claims?*
> *Did the deploy leave any units in a failed state?*
>
> Linux-only (everything assumes systemd + the unified cgroup
> hierarchy). Three are read-only; `journal-vacuum.sh` deletes
> archived journals only when given `--apply`. None of them
> reloads or restarts a unit.

## What's in here

| Script | What it does |
|---|---|
| [`boot-time-analyzer.py`](boot-time-analyzer.py) | Wrap `systemd-analyze {time, blame, critical-chain}`, parse output, flag units slower than `--slow-threshold` as warnings (the exit status stays 0; a threshold that is not a finite number exits 2). Output it cannot parse (no "Startup finished" total, a `blame` line that is not a span and a unit) exits 2. Schema-v1 JSON for trend tracking. |
| [`journal-vacuum.sh`](journal-vacuum.sh) | Safety wrapper for `journalctl --vacuum-{time,size}`, both in one call. Reports bytes freed by diffing `journalctl --disk-usage` before/after. Does not vacuum when the journal's partition has less free space than `--refuse-below-free-mb` (200 MB by default; 0 turns the check off): a partition that full is looked into first, since the journal may record what filled it, and the option never deletes to make room, and refuses a limit of 0, which journalctl reads as no limit. Dry-run by default. A failing journalctl or df exits 2 with its message, and so does a vacuum that could not delete a file (journalctl prints "Failed to delete ... Permission denied" and still exits 0: run it as root). |
| [`cgroup-snapshot.sh`](cgroup-snapshot.sh) | Poll cgroup v2 metrics for one path under `/sys/fs/cgroup/`: once, then every `--interval` seconds within `--duration`. Captures `cpu.stat`, `memory.current`, and Pressure Stall Information (`{cpu,memory,io}.pressure`). A file the kernel leaves out (no `memory.current` on the root cgroup or where the memory controller is off) gives `null`, never 0. NDJSON timeseries + summary. A cgroup removed during the run leaves a partial series, kept, and exits 2. Refuses on cgroup v1 hosts. |
| [`unit-status-checker.py`](unit-status-checker.py) | Verify a list of systemd units' `ActiveState`/`SubState`/`LoadState`/`Result` via `systemctl show`. Exit 1 if any unit isn't in `--expected-state` or its `LoadState` is not `loaded`; exit 2 if `systemctl show` fails for a unit (for example no user bus with `--user`), after checking the rest. Designed for post-deploy verification + cron health checks. |

Every script supports `--help`, `--version`, `--dry-run`,
`--json-report=PATH`, `--log-level=LEVEL`.

## Why these four (and not all the obvious tools)?

Left out on purpose: `service-dep-graph`, `cgroup-quota-enforcer`, `journal-cleaner`, `process-tree-snapshot`, `btop-config-bootstrap`. The reasons:

- **`service-dep-graph`** would re-implement `systemctl
  list-dependencies`; net new value is minimal.
- **`cgroup-quota-enforcer`** is a root-only mutation tool. Use
  `systemd-run --slice=…` directly; it needs no wrapper.
- **`journal-cleaner`** is exactly what `journal-vacuum.sh` is:
  renamed for clarity, plus the safety rails.
- **`process-tree-snapshot`** overlaps with the development category's
  [`gdb-attach.sh`](../development/gdb-attach.sh).
- **`btop-config-bootstrap`** is config templating; low value.

The four shipped here cover the **observable + verifiable** parts of
systemd ops without adding mutable surface area.

> :warning: **No `atop` wrapper here.** atop usually runs as root,
> so check your distribution's security advisories for it before
> deploying it. For an interactive view, [`btop`](https://github.com/aristocratos/btop)
> or [`bottom`](https://github.com/ClementTsang/bottom) are
> documented in the decision matrix.

## Recommended adoption sequence

Commands on this page use the names `bin/install.sh` gives the
scripts, `utilifex-system-<name>`.

1. **First: `unit-status-checker.py` after every deploy.** Check
   the 5-10 units that *must* be running. Fail the deploy if any is
   `inactive` / `failed` / `not-found`.
2. **Then: `journal-vacuum.sh` on a weekly cron.** `--keep-time
   30d --keep-size 2G` is a sane default for most servers. Keep the
   `--refuse-below-free-mb` check on: on a partition with less free
   space than that, the script stops without vacuuming, so a nearly
   full disk is looked into before the journal that may explain it
   is deleted.
3. **Then: `boot-time-analyzer.py` after every kernel/distro
   upgrade.** Boot-time regressions are silent until someone
   reboots a year later; landing the JSON in monitoring catches
   them. Recipe:
   [`boot-time-debug.md`](recipes/boot-time-debug.md).
4. **First "what's eating the CPU?": `cgroup-snapshot.sh`.** Sample
   the suspect cgroup for 5 minutes. PSI's `some avg10` tells you
   whether tasks are stalled (>0% sustained = real contention).
   Recipe:
   [`cgroup-resource-isolation.md`](recipes/cgroup-resource-isolation.md).

## Universal flags & contracts

- `--json-report=PATH` writes a schema-v1 JSON report. Same shape as
  every other category.
- `--dry-run` lists what would happen without running it; for
  `journal-vacuum.sh` it overrides `--apply`.

## Universal escape hatches

- `utilifex-system-boot-time-analyzer --slow-threshold 0.5` for tighter regression
  alerts on hosts where boot is otherwise fast.
- `utilifex-system-journal-vacuum --apply`: explicit opt-in to actually delete.
- `utilifex-system-cgroup-snapshot --interval 0.5` for sub-second resolution
  on short-lived workloads.
- `utilifex-system-unit-status-checker --user` for user-scope timers/services
  (`systemctl --user`).

## A word on permissions

- `boot-time-analyzer.py` and `unit-status-checker.py`: read-only;
  no root needed.
- `cgroup-snapshot.sh`: read-only; no root needed for cgroups your
  user owns. Cross-user cgroups need root.
- `journal-vacuum.sh`: reading journal usage works for members of
  the `systemd-journal` group; `--apply` deletes files under
  `/var/log/journal` and needs root.

## See also

- [`decision-matrix.md`](decision-matrix.md): systemd vs alternatives;
  cgroups v2 vs containers' own quotas; btop / bottom / glances /
  atop; systemd-cgtop; podman quadlets; ss; lsof.
- [`recipes/boot-time-debug.md`](recipes/boot-time-debug.md):
  triage a slow boot from `systemd-analyze` to a fix.
- [`recipes/journal-rotation-policy.md`](recipes/journal-rotation-policy.md):
  design a journal-vacuum policy that matches your storage budget.
- [`recipes/cgroup-resource-isolation.md`](recipes/cgroup-resource-isolation.md):
  read PSI and decide between weight and max limits.
