# `development`: debugging tools decision matrix

> Pick the right hammer. The four scripts in this category wrap two
> of these tools (strace, gdb); the others are for situations they
> can't reach.

## Quick verdict

- **`strace`** for "what files / sockets is this process touching?"
  Cheap, ubiquitous, no special privileges beyond ptrace. The toolkit
  ships a wrapper.
- **`gdb`** for "what is this process *doing right now*?" Stuck
  threads, deadlocks, post-crash core file analysis. The toolkit
  ships a wrapper.
- **`rr` (record-replay)** for any C/C++ Heisenbug: record once,
  then replay and reverse-step until you find the cause. The single most
  valuable debugger upgrade you can make if you do C++.
- **`bpftrace`** for "this needs to be seen in production *without*
  attaching gdb." Low-overhead kernel-level tracing. Requires Linux
  4.9+ and root.
- **`perf`** for CPU profiling. Flame graphs, cache misses, branch
  mispredicts. Pair with Brendan Gregg's `FlameGraph` repo.
- **`valgrind`** for memory bugs in C/C++ when rr isn't available.
  Slow (10-50× overhead) but exhaustive.
- **`heaptrack`** for memory *growth* analysis in long-running
  C++ processes. Lighter overhead than valgrind massif.
- **`lldb`** if you're on macOS or develop with the Apple toolchain.
  Comparable to gdb feature-wise.

## Comparison

| Tool | What it tells you | Overhead | Privileges | OS |
|---|---|---|---|---|
| **`strace`** | Syscall sequence, args, return values, errors | 5-30× slowdown on syscall-heavy code | ptrace | Linux |
| **`gdb`** | Per-thread backtraces, registers, variable values | Stops the process while attached | ptrace | Linux, BSD |
| **`rr`** | Full deterministic replay of any execution | 1.2-3× during record | user (no root) | Linux x86_64 only |
| **`bpftrace`** | Custom kernel/user-space probes via eBPF | Low | root + kernel ≥ 4.9 | Linux only |
| **`perf`** | CPU sampling, hardware counters, flame graphs | 1-5 % during sample | usually root for kernel events | Linux |
| **`valgrind`** | Memory leaks, use-after-free, uninitialized reads | 10-50× slowdown | user | Linux, macOS, *BSD |
| **`heaptrack`** | Memory allocations over time, top allocators | 1.5-3× slowdown | user | Linux |
| **`lldb`** | gdb-equivalent for the LLVM toolchain | similar to gdb | ptrace | macOS, Linux |
| **`ltrace`** | Library-call tracing (vs strace's syscalls) | similar to strace | ptrace | Linux |

## Which one for which question

| Question | Best tool |
|---|---|
| "Why does the server take 3 seconds to start?" | `strace -c -f -T -e trace=openat,connect ./server` (or the toolkit's `strace-summary.sh`) |
| "What is this stuck process doing right now?" | `gdb -batch -p PID` (or the toolkit's `gdb-attach.sh`) |
| "An intermittent crash doesn't reproduce in the debugger." | `rr record ./bin && rr replay` |
| "Why is this Go/Rust/C++ binary slow under load?" | `perf record -F 99 -a -g; perf script \| flamegraph.pl` |
| "Where is this 50 GB memory leak coming from?" | `heaptrack ./bin` (C++) |
| "Why is this code reading uninitialized memory?" | `valgrind --tool=memcheck ./bin` |
| "Production is slow; a debugger can't be attached." | A `bpftrace` one-liner, or a BCC tool such as `tcpaccept-bpfcc` |
| "What library functions is this calling?" | `ltrace ./bin` |

## Composition with `utilifex`

| `utilifex` script | Pairs with | When |
|---|---|---|
| `dep-checker.py` | `gdb`, `strace`, `rr` | Run before deploy: ensure debugging tools are installed at the version you actually need. |
| `log-anomaly-watcher.py` | `gdb-attach.sh` | When the watcher fires, capture the live process state with `utilifex-development-gdb-attach --pid $(pgrep ...) --core /tmp/forensic.core`. |
| `strace-summary.sh` | `gdb-attach.sh` | Use strace first to characterize *what* (file? socket? syscall?). Use gdb second to characterize *why*. |
| `gdb-attach.sh` | `rr` (when available) | gdb tells you the current state; rr lets you ask why the process *got* to that state. |

## Why this category has no wrappers for `rr` / `bpftrace` / `perf` / `valgrind`

- **`rr`**: requires kernel `perf_event_paranoid=1` (or root); the
  trace artifacts are large and binary; replay needs the original
  binary. A useful wrapper would be a recipe + a recording script,
  but the recording script is trivial and the value is in the
  workflow, not the wrapper.
- **`bpftrace`**: the value is in the script *contents* (what probes
  to attach where), not in invocation. A wrapper would be superficial.
- **`perf`**: the canonical workflow is `perf record` →
  `flamegraph.pl`, and it belongs to the performance category:
  [`flamegraph-from-perf.sh`](../performance/flamegraph-from-perf.sh)
  records perf samples and renders them as a flamegraph SVG.
- **`valgrind` / `heaptrack`**: language-specific (C/C++); their
  output is already structured. Better to reference Brendan Gregg's
  guides than to wrap thinly.

## Sources

- [Brendan Gregg: Linux Performance](https://www.brendangregg.com/linuxperf.html)
- [BPF Performance Tools (book)](https://www.brendangregg.com/bpf-performance-tools-book.html)
- [rr documentation](https://rr-project.org/)
- [bpftrace one-liners](https://github.com/bpftrace/bpftrace/blob/master/docs/tutorial_one_liners.md)
