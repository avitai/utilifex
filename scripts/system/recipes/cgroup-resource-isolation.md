# Recipe: read PSI and decide between weight and max limits

> **Outcome:** you sample a suspect service's cgroup, read the
> Pressure Stall Information correctly, and pick the right
> intervention: `CPUWeight=` (relative share) vs `CPUQuota=`
> (hard cap, written to the cgroup's `cpu.max`), `MemoryHigh=` (back-pressure) vs `MemoryMax=`
> (OOM gate).

## Why bother?

`top` lies. A process at 99% CPU might be the *only* process
busy on a system that's 95% idle: that's healthy. PSI tells
you what `top` can't: **how much time tasks are stalled
waiting for CPU / memory / I/O.**

Three numbers matter:

- `some avg10` (in `cpu.pressure` / `memory.pressure` /
  `io.pressure`): average percent of *some* tasks stalled in
  the last 10 seconds.
- `full avg10`: percent of time *all* non-idle tasks were stalled
  at once (most useful for memory and I/O).
- `total`: cumulative microseconds stalled since boot.

`some avg10 = 0.0` means everything is fine. `some avg10 = 30+`
means some task was stalled for about a third of the last 10
seconds. Sustained `full avg10 > 0` on memory or I/O is a real
degradation: that's when to act.

## Prerequisites

- Linux ≥ 4.20 (the first kernel with PSI).
- cgroup v2 unified hierarchy. Check with:

  ```bash
  cat /sys/fs/cgroup/cgroup.controllers
  ```

  On v2 the file exists and lists controllers such as
  `cpu io memory`. If `/sys/fs/cgroup/` has
  separate subsystem dirs (cpu/, memory/, …), you're on v1:
  upgrade your distro or set `systemd.unified_cgroup_hierarchy=1`.

## Steps

### 1. Find the cgroup of the suspect service

```bash
systemctl status myapp.service | grep CGroup
# or:
cat /proc/$(pgrep myapp)/cgroup
```

Output looks like `/system.slice/myapp.service`. The path under
`/sys/fs/cgroup/` is the same.

### 2. Sample for 5 minutes

```bash
scripts/system/cgroup-snapshot.sh \
    --cgroup system.slice/myapp.service \
    --duration 300 \
    --interval 1 \
    --ndjson /tmp/cg.ndjson \
    --json-report=/tmp/cg.json
```

5 minutes is a sweet spot: long enough to outlast a GC pause /
cache fill, short enough that you can still triage at the
keyboard.

### 3. Read the NDJSON

```bash
jq -r '"\(.ts_unix) cpu_psi=\(.cpu_psi_avg10) mem_psi=\(.mem_psi_avg10) io_psi=\(.io_psi_avg10) mem=\(.mem_current_bytes / 1048576 | floor)MB"' \
    /tmp/cg.ndjson
```

Decision tree:

- **`cpu_psi_avg10` sustained > 5%** → CPU contention. Either
  give this cgroup more CPU (raise its `CPUWeight=`, e.g. 200) or
  starve a noisier neighbour (`CPUWeight=idle` on the noisy one).
- **`mem_psi_avg10` sustained > 1%** → memory pressure. The
  process is reclaiming pages instead of doing work. Either
  raise `MemoryHigh=` or fix the leak (see
  [`../../performance/recipes/memory-leak-hunt.md`](../../performance/recipes/memory-leak-hunt.md)).
- **`io_psi_avg10` sustained > 5%** → disk I/O is the
  bottleneck. Either move the workload to faster storage or
  apply `IOWeight=` to deprioritize bulk-write neighbours.

If all three PSI lines stay near 0, the cgroup is healthy:
look elsewhere (network? upstream API? lock contention inside
the process?).

### 4. Apply the intervention

Drop-in for the unit:

```bash
sudo mkdir -p /etc/systemd/system/myapp.service.d/
sudo tee /etc/systemd/system/myapp.service.d/limits.conf <<EOF
[Service]
# Relative CPU share among siblings (default 100; range 1-10000).
CPUWeight=200

# Soft memory cap; the kernel reclaims aggressively above this.
MemoryHigh=4G

# Hard memory cap; OOM-kill above this.
MemoryMax=6G

# Relative I/O share among siblings (default 100; range 1-10000).
IOWeight=200
EOF
sudo systemctl daemon-reload
sudo systemctl restart myapp.service
```

**Pick `High` over `Max`** for non-critical services: the
kernel will throttle without killing.

**Pick `Max` over `High`** for misbehaving services where
you'd rather see an OOM than uncapped growth.

### 5. Re-sample to confirm

```bash
scripts/system/cgroup-snapshot.sh \
    --cgroup system.slice/myapp.service \
    --duration 300 --interval 1 \
    --ndjson /tmp/cg-after.ndjson \
    --json-report=/tmp/cg-after.json

jq '{cpu: .counts.cpu_delta_usec, mem_max: .counts.mem_max_bytes}' \
   /tmp/cg-after.json
jq -s '{cpu_psi_max: (map(.cpu_psi_avg10) | max),
        mem_psi_max: (map(.mem_psi_avg10) | max),
        io_psi_max: (map(.io_psi_avg10) | max)}' /tmp/cg-after.ndjson
```

The PSI values live only in the NDJSON; the report's `counts`
hold the memory and CPU totals. PSI should drop, and
`mem_max_bytes` should stay ≤ `MemoryMax`.

## Verification

- After-fix PSI is lower than before.
- `mem_max_bytes` ≤ `MemoryMax` you configured.
- `systemctl status myapp.service` shows it as `active
  (running)`, and `systemctl show -p NRestarts myapp.service`
  has not grown.

## Rollback

```bash
sudo rm /etc/systemd/system/myapp.service.d/limits.conf
sudo systemctl daemon-reload
sudo systemctl restart myapp.service
```

cgroup limits are immediate: no reboot.

## Anti-patterns

- **Acting on `top` percentages alone.** A process at 99% CPU on
  an idle host isn't a problem. Watch PSI.
- **`CPUQuota=50%`** when you mean "this is a low-priority job".
  Use `CPUWeight=10` instead. `CPUQuota` is a hard cap; weight
  is relative, which better matches the intent.
- **`MemoryMax=` without `MemoryHigh=`**. The cgroup goes from
  fine to OOM-killed with no warning. Set `High=` ≈ 70% of
  `Max=` for a back-pressure window.
- **Reading `total` PSI without `avg10`**. `total` is cumulative
  since boot; a one-second incident shows up forever. `avg10`
  is the actionable signal.
- **Setting limits on the root cgroup**. They cascade in
  surprising ways. Limit unit-by-unit.
