# `performance`: guide

> Benchmarking and profiling helpers. The four shipped here answer:
>
> *Did this change make the code slower?*
> *Where in the call graph is time being spent?*
> *Is this thing leaking memory or just warming caches?*
>
> They're CI-friendly (no root for the common case) and use
> schema-v1 JSON so they compose with the rest of `utilifex`.

## What's in here

| Script | What it does |
|---|---|
| [`hyperfine-runner.sh`](hyperfine-runner.sh) | Drive `hyperfine` with CI-friendly defaults: `--warmup 3`, `--min-runs 10`, optional native JSON (`--hyperfine-json`) and Markdown (`--markdown-out`) export, schema-v1 report. Pairs with `bench-regression-check.py`. |
| [`bench-regression-check.py`](bench-regression-check.py) | Compare two `hyperfine --export-json` files, fail CI (exit 1) if any command's mean got slower by more than `--max-pct` (default 10%), ignoring deltas under `--noise-threshold-s` (default 5 ms). A baseline command missing from the current run, an entry without a positive mean, or (with `--strict`) a command with no baseline exits 2: the comparison could not be made. Closes the upstream gap that hyperfine itself doesn't track baselines. |
| [`flamegraph-from-perf.sh`](flamegraph-from-perf.sh) | One-shot `perf record` to flamegraph SVG. Auto-detects [`inferno-flamegraph`](https://github.com/jonhoo/inferno) (Rust port; faster) vs [`flamegraph.pl`](https://github.com/brendangregg/FlameGraph) (the original Perl), before recording. Exits 2, writing nothing, when perf records no samples or a stage fails. |
| [`memory-usage-tracker.sh`](memory-usage-tracker.sh) | Read `/proc/<pid>/status` once, then every `--interval` seconds within `--duration` (`floor(DURATION / INTERVAL) + 1` samples; decimals allowed), emit per-sample NDJSON + a schema-v1 summary (RSS first/last/min/max/growth). A process that ends during the run leaves a partial series, kept, and exits 2. Linux-only; no root needed for own processes. |

Every script supports `--help`, `--version`, `--dry-run`,
`--json-report=PATH`, `--log-level=LEVEL`.

## Why these four (and not all the obvious tools)?

Left out on purpose: `bottleneck-detector`, `parca-baseline-comparator`, `samply-record`. The reasons:

- **`bottleneck-detector`** combining perf+iostat+mem is essentially
  Brendan Gregg's "Linux Performance in 60 Seconds" runbook:
  better followed by hand than wrapped. For the CPU side, see
  [`recipes/cpu-flamegraph-walkthrough.md`](recipes/cpu-flamegraph-walkthrough.md).
- **`parca-baseline-comparator`** would require a running Parca
  server; out of scope for a stock CI runner.
- **`samply`** is interactive (output viewed in Firefox Profiler);
  CI doesn't have a UI to view the result. Use it locally.

The four shipped here cover the **non-interactive, CI-applicable**
core of the workflow.

## Recommended adoption sequence

Commands on this page use the names `bin/install.sh` gives the
scripts, `utilifex-performance-<name>`.

1. **First, `hyperfine-runner.sh` for one hot path.** Pick the
   command that defines your project's "fast path" (test runner,
   compile, primary CLI). Land a baseline JSON in `bench/baseline.json`.
2. **Next, `bench-regression-check.py` as a CI gate.** PR-time
   workflow: rerun the benchmark, compare against the in-repo
   baseline, fail above `--max-pct 10`. Recipe:
   [`ci-perf-gates.md`](recipes/ci-perf-gates.md).
3. **First "why is this slow?", `flamegraph-from-perf.sh`.** Run
   it against the slow workload, open the SVG, identify the wide
   tower. Link the SVG in the PR description so reviewers see the
   evidence.
4. **First memory-leak suspicion, `memory-usage-tracker.sh`.**
   Sample for a representative workload (≥30 minutes), open the
   NDJSON in jq/Python, check whether RSS climbs monotonically
   (leak) or sawtooths (GC working as designed). Recipe:
   [`memory-leak-hunt.md`](recipes/memory-leak-hunt.md).

## Universal flags & contracts

- `--json-report=PATH` writes a schema-v1 JSON report. Same shape as
  every other category.
- `--dry-run` prints what would be done without invoking
  hyperfine / perf / sleeping.
- `--log-level=LEVEL` sets log verbosity (`DEBUG`, `INFO`, `WARN`,
  `ERROR`).

## Universal escape hatches

- `utilifex-performance-hyperfine-runner --shell-none` for sub-5ms commands (avoids
  shell-startup overhead correction noise).
- `utilifex-performance-hyperfine-runner --prepare 'sync; echo 3 > /proc/sys/vm/drop_caches'`
  to reset filesystem caches between runs (root needed).
- `utilifex-performance-bench-regression-check --noise-threshold-s 0.020`
  to ignore deltas under 20ms absolute.
- `utilifex-performance-flamegraph-from-perf --freq 999` for tighter-grained sampling
  on short-lived processes.
- `utilifex-performance-memory-usage-tracker --interval 0.1` for sub-second sampling
  if you suspect a thrashing GC.

## A word on permissions

`perf record` is limited by `/proc/sys/kernel/perf_event_paranoid`.
perf_event_open(2) lists the values: `2` "allow only user-space
measurements", `1` "allow both kernel and user measurements", `0`
"allow access to CPU-specific data but not raw tracepoint samples",
`-1` "no restrictions". So sampling **your own process** works at
`2` or below, with kernel frames only at `1` or below. A value above
`2` is not described in that page; some distributions' kernels use it
to refuse perf to unprivileged users altogether (an Ubuntu 6.8 kernel
reads `4` with no sysctl setting it).
`CAP_PERFMON` (or root) lifts these limits, and attaching to another
user's process needs it. See
[`docs/threat-model.md`](../../docs/threat-model.md) for the
trade-offs.

For deeply locked-down hosts, the [development category](../development/recipes/prod-debug-without-root.md)
recipe shows the workarounds (temporarily relax `ptrace_scope`,
grant CAP_SYS_PTRACE, use /proc reads only).

## See also

- [`decision-matrix.md`](decision-matrix.md): perf vs samply vs
  Parca/Pyroscope; flamegraph.pl vs inferno; hyperfine vs criterion;
  valgrind vs heaptrack vs async-profiler.
- [`recipes/ci-perf-gates.md`](recipes/ci-perf-gates.md): wire
  hyperfine + bench-regression-check into a PR pipeline.
- [`recipes/cpu-flamegraph-walkthrough.md`](recipes/cpu-flamegraph-walkthrough.md):
  reading a flamegraph for the first time.
- [`recipes/memory-leak-hunt.md`](recipes/memory-leak-hunt.md):
  use `memory-usage-tracker.sh` and follow-up tools.
