# Recipe: first-time CPU flamegraph walkthrough

> **Outcome:** you take a slow workload, capture a CPU sample,
> generate a flamegraph SVG, and identify the function eating
> the CPU.

## Why a flamegraph?

A flamegraph plots **frame depth on the Y-axis and sample share on
the X-axis**. Wide towers = lots of CPU time spent in that call
path. The visual is dense: a 30-second workload renders into one
SVG that reveals the slow function at a glance.

## Prerequisites

- Linux with `perf` installed (`linux-tools-generic` on Ubuntu,
  `linux-perf` on Debian).
- Either `inferno-flamegraph` (Rust port; faster) or
  `flamegraph.pl` (Perl original) installed.
- A workload that's CPU-bound for at least 10 seconds.

`kernel.perf_event_paranoid` decides what an unprivileged user may
record. perf_event_open(2): `2` "allow only user-space measurements",
`1` "allow both kernel and user measurements". A value above `2` is
not described there; some distributions' kernels use it to refuse
perf to unprivileged users altogether. If `perf record` is refused,
or you want kernel frames in the graph:

```bash
# Temporarily allow user and kernel samples of your own processes.
sudo sysctl kernel.perf_event_paranoid=1
```

This relaxation is per-host. Note the previous value first
(`sysctl kernel.perf_event_paranoid`) and restore it afterwards.

## Steps

### 1. Pick the target

Two modes:

- **Attach to a running process** (server, daemon):

  ```bash
  scripts/performance/flamegraph-from-perf.sh \
      --pid 1234 --duration 30 --output /tmp/server.svg
  ```

- **Run a fresh command and sample its child**:

  ```bash
  scripts/performance/flamegraph-from-perf.sh \
      --output /tmp/cli.svg \
      -- ./target/release/mybin < bench/corpus-10k.txt
  ```

The `-- COMMAND` form runs the command under `perf record`, which
follows its children, so even short-lived workloads get sampled
cleanly. In this form perf records until the command exits;
`--duration` applies only to `--pid`.

### 2. Read the JSON report (optional)

If you added `--json-report=/tmp/r.json` to the command:

```bash
jq . /tmp/r.json
```

Confirm `status` is `success` and `counts.flamegraph_bytes` is
non-zero. The script exits 2 with a `perf record exited ...` entry in
`errors`, naming the kernel's `perf_event_paranoid`, when perf leaves
an empty data file, and likewise when `perf script` or the renderer
fails; `--output` is then left as it was. With `-- COMMAND`, perf
exits with the command's own status, so a command that exits non-zero
after samples were recorded gives a warning, not a failure. The
script does not count samples: a recording with few still goes to
the renderer. A sparse graph usually means the
workload was too short
(raise `--duration` when attaching with `--pid`) or the sampling
frequency too low (raise `--freq`, for example to 999).

### 3. Open the SVG

```bash
xdg-open /tmp/cli.svg     # Linux desktop
open /tmp/cli.svg         # macOS (if perf was run on a Linux container)
```

Or upload to a CI artifact and view in the browser. The SVG is
interactive: click any frame to zoom, search by symbol with Ctrl-F.

### 4. Read the picture

Three patterns to look for:

- **One wide tower.** A function (or path) is dominating CPU. That's
  the place to start. Click the tower; the X-axis percentage shows
  exactly how much wall time it owns.
- **A flat top with many small towers.** No single hot path; the
  workload is allocator/serialization/parsing-bound across many
  callers. Often a sign that the *strategy* is wrong, not a single
  function.
- **A wide tower made of `[unknown]` / `??` frames.** Symbols
  didn't resolve. Common causes:
  - Stripped binary (`-g` not used at build time).
  - JIT'd code without a perf-map (Java, Node).
  - Kernel frames with `kernel.perf_event_paranoid` above `1`, which
    allows user-space samples only.

For Rust binaries: release builds keep function symbols but omit
frame pointers, and the script records with `perf record -g`, which
walks frame pointers. For complete stacks, build with
`RUSTFLAGS="-C force-frame-pointers=yes"`.

### 5. Compare before / after

After fixing the hot path, regenerate the flamegraph:

```bash
scripts/performance/flamegraph-from-perf.sh \
    --output /tmp/cli-after.svg \
    -- ./target/release/mybin < bench/corpus-10k.txt
```

Open both SVGs side-by-side. The previously wide tower should be
narrower (relative samples), or absent (function eliminated).

For automated comparison, also run `hyperfine-runner.sh` before and
after: the flamegraph shows *where* time was spent; hyperfine
shows *how much* time changed.

## Verification

- The SVG opens in a browser with clickable frames.
- Just above the root, stacks start at the program's entry point
  (`_start`, `main`, or a thread start routine).
- The top-most frames are leaf functions (no children).

## Rollback

Flamegraph generation is purely observational. No state changes.
The temp `perf.data` file is cleaned up by the script's trap.

If you raised `kernel.perf_event_paranoid`:

```bash
sudo sysctl kernel.perf_event_paranoid=<previous value>
```

## Anti-patterns

- **Sampling for 1 second.** Statistical noise dominates; you'll
  see ghost towers that aren't real. 10s minimum, 30s typical.
- **Sampling at 9 Hz.** You miss most of the call graph. Default
  99 Hz is a sweet spot (chosen to avoid lock-step with 100Hz
  things).
- **Reading the SVG without a workload.** `flamegraph-from-perf.sh
  -- sleep 10` produces a graph with no useful information. Sample
  something doing actual work.
- **Trusting `[unknown]` frames.** If 50% of the graph is unknown,
  the data is unreadable; fix symbol resolution first.
- **Conflating CPU flamegraphs with wall-time profiling.** A CPU
  flamegraph shows time *on CPU*. A program blocked on I/O for 10
  minutes barely shows up. For off-CPU time, use
  `perf record --off-cpu` (where your perf supports it) or a
  dedicated wall-clock profiler.
