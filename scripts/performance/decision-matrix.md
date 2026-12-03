# `performance`: third-party tools decision matrix

> The four scripts in this category are CI-friendly micro-benchmark
> and sampling-profile glue. This matrix picks the bigger pieces of
> the profiling ecosystem.

## Quick verdict

- **For CLI benchmarks: install [`hyperfine`](https://github.com/sharkdp/hyperfine).**
  Statistical rigor (mean/stddev/min/max), warmup runs, parameter
  sweeps, JSON/Markdown export. The toolkit's `hyperfine-runner.sh` provides
  the CI defaults; `bench-regression-check.py` provides the
  baseline-vs-current gate hyperfine itself doesn't have.
- **For Linux on-CPU sampling: `perf record` + flamegraph.** Stock
  Linux toolchain; the wrapper + recipe combo is the lowest-friction
  workflow. Use `inferno-flamegraph` over `flamegraph.pl` if both are
  available: it's a faster Rust port.
- **For cross-platform sampling: install [`samply`](https://github.com/mstange/samply).**
  Built on `perf` on Linux, `xperf` on Windows, native sampling on
  macOS. Output is a profile that opens in the Firefox Profiler UI.
  Best for *interactive* investigations on a developer machine.
- **For continuous fleet profiling: pick [Parca](https://parca.dev)
  or [Pyroscope](https://github.com/grafana/pyroscope).** Parca is
  open-source-first and Polar-Signals-led; Pyroscope was acquired by
  Grafana Labs and integrates natively with Grafana Cloud. eBPF-based,
  always-on, language-agnostic.
- **For Rust microbenchmarks: install [`criterion`](https://github.com/bheisler/criterion.rs)**:
  it's the de facto standard. Hyperfine is for *whole-program* CLI
  benchmarks; criterion is for *function-level* benchmarks.
- **For dynamic kernel/process tracing: `bpftrace`.** One-liners
  for "what syscalls is this process making?" / "what's slow on
  the I/O path?". See the development category's
  [`prod-debug-without-root.md`](../development/recipes/prod-debug-without-root.md)
  for the safety story.
- **For memory profiling: `heaptrack` (Linux) or
  `valgrind --tool=massif` (cross-Unix).** Both are heavy
  (10-50× slowdown): use them after `memory-usage-tracker.sh` has
  confirmed there's actually a leak.
- **For JVM workloads: `async-profiler`.** Native-extension sampling
  profiler that works around the JVM-safepoint bias of older tools.

## Comparison

### Microbenchmarking / CLI timing

| Tool | Replaces | Strengths | Weaknesses |
|---|---|---|---|
| **`hyperfine`** | `time(1)` for benchmarks | Stat rigor; warmup/preparation; parameter sweep; JSON/Markdown export | CLI/whole-program only; no per-function profiling |
| **`time`** (built-in) | n/a | Always available; one number | No statistics; no warmup; not comparable across runs |
| **`criterion.rs`** | Rust `bench` | Function-level; HTML reports; statistical regression detection | Rust-only |
| **`pytest-benchmark`** | hand-rolled timing | pytest-native; HTML reports | Python-only |
| **`bench`** (Bencher) | n/a | Cross-language harness; CI-as-a-service | Hosted; cost trade-off |

### Sampling profilers

| Tool | Replaces | Strengths | Weaknesses |
|---|---|---|---|
| **`perf`** | n/a (the reference) | In-tree on Linux; lowest overhead; full hardware-counter support | Linux-only; root often needed; output is raw |
| **`samply`** | local `perf` workflow | Cross-platform; output → Firefox Profiler UI; built atop perf on Linux | Smaller community; interactive UI, not CI-friendly |
| **`bpftrace`** | static-instrumented profilers | eBPF-driven; aggregates kernel + user; one-liners | Root needed; kernel ≥ 5.x required |
| **`bcc`** | older eBPF toolkits | Python interface to eBPF; mature catalog | Heavier than bpftrace for one-liners |
| **`async-profiler`** | hsdis / VisualVM | JVM safepoint-bias-free; allocation profiling | JVM-only |

### Continuous (fleet) profilers

| Tool | Maintained by | Strengths | Weaknesses |
|---|---|---|---|
| **Parca** | Polar Signals | OSS-first; cleaner Prometheus integration; eBPF-based | Smaller ecosystem than Pyroscope |
| **Pyroscope** | Grafana Labs | Native Grafana Cloud; broad lang support; multi-tenancy | Tied tighter to Grafana |
| **Datadog Continuous Profiler** | Datadog | Mature, polished UI | Hosted; cost |
| **Polar Signals Cloud** | Polar Signals | Hosted Parca | Hosted |

### Flamegraph rendering

| Tool | Replaces | Strengths | Weaknesses |
|---|---|---|---|
| **`inferno-flamegraph`** | flamegraph.pl | Rust port; faster; library access; same SVG output | Less widely used than the Perl original |
| **`flamegraph.pl`** | n/a (the reference) | Brendan Gregg's original; everyone knows it | Perl; slower on big traces |
| **`cargo-flamegraph`** | manual perf+collapse+flamegraph | Wraps the whole pipeline for Cargo projects | Rust-flavored ergonomics |
| **`hotspot`** (KDE) | flamegraph + UI | GUI; perf.data inspector | Linux-desktop-only |

### Memory profilers

| Tool | Replaces | Strengths | Weaknesses |
|---|---|---|---|
| **`memory-usage-tracker.sh`** (this) | hand-rolled `top` polling | No deps; produces NDJSON + summary | No allocation-site detail (use heaptrack for that) |
| **`heaptrack`** | Massif | Per-allocation backtraces; lightweight; KDE GUI | Linux-only |
| **`valgrind --tool=massif`** | n/a | Mature; stable across kernels | 10-50× slowdown |
| **`bytehound`** | heaptrack/Massif | `LD_PRELOAD` capture with full stack traces | Must be preloaded at process start; smaller community |
| **`perf mem` / `perf c2c`** | n/a | NUMA / false-sharing analysis | Niche; root needed |

## When does a toolkit script overlap with the third-party tool?

| Toolkit script | Overlaps with | Difference |
|---|---|---|
| `hyperfine-runner.sh` | running `hyperfine` directly | Adds CI defaults, schema-v1 summary alongside hyperfine's native JSON, and Markdown export wiring. |
| `bench-regression-check.py` | running `hyperfine --runs N a b c` interactively | Compares two *separate* runs across PRs, which is what CI actually needs. |
| `flamegraph-from-perf.sh` | the perf+collapse+flamegraph pipeline by hand | Picks the toolchain (inferno preferred), wires the temp files, and emits a schema-v1 report alongside the SVG. |
| `memory-usage-tracker.sh` | `top -p PID` / `ps -o rss --pid PID` in a loop | Captures NDJSON timeseries and rolls the first/last/min/max/growth into the JSON report. |

## What this toolkit does not replace

- **The profiler itself.** No sampler ships here; the script wraps `perf`.
- **The flamegraph renderer.** The script picks `inferno` or `flamegraph.pl`:
  both upstream tools.
- **The benchmark harness for compiled microbenchmarks.** Use
  `criterion.rs` for Rust, `pytest-benchmark` for Python, etc.
- **Continuous profiling.** Run Parca or Pyroscope; the wrapper
  layer here is for ad-hoc investigation, not always-on.

## Migration triggers

| If you're using… | …and you hit this pain | …switch to | Recipe |
|---|---|---|---|
| `time ./bin` | "How sure is it that this is faster?" | `hyperfine-runner.sh` | [`ci-perf-gates.md`](recipes/ci-perf-gates.md) |
| Manual perf+flamegraph | "Nobody can remember the pipeline" | `flamegraph-from-perf.sh` | [`cpu-flamegraph-walkthrough.md`](recipes/cpu-flamegraph-walkthrough.md) |
| `top -p PID` to suspect leaks | "Was that climb a leak or just warmup?" | `memory-usage-tracker.sh` (then heaptrack) | [`memory-leak-hunt.md`](recipes/memory-leak-hunt.md) |
| Eyeballing CI bench output | "A 30% regression got merged last month" | `utilifex-performance-bench-regression-check --max-pct 10` | [`ci-perf-gates.md`](recipes/ci-perf-gates.md) |
