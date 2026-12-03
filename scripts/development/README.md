# `development`: guide

> Debugging, profiling, and dependency-checking helpers. The four
> scripts target the questions you ask most often when something
> isn't behaving:
>
> *Are all the right tools installed?*
> *Is the log noisier than usual right now?*
> *What syscalls is this thing actually making?*
> *What is this stuck process doing?*

## What's in here

| Script | What it does |
|---|---|
| [`dep-checker.py`](dep-checker.py) | Read a TOML spec listing required commands (with optional `min` versions); verify each is installed at an acceptable version. Designed as a deploy preflight. JSON report. |
| [`log-anomaly-watcher.py`](log-anomaly-watcher.py) | Read journalctl or a log file, count regex matches, alert (stderr + JSON line) when a pattern reaches its threshold. Two modes: `--once` counts every match in what the source holds now (no time window: narrow the input with `--since`, which applies to `--journalctl` only, or the file you pass; cron-friendly), `--follow` counts matches within a sliding `--window` (at most 62135596800 seconds) as lines arrive (systemd-friendly). Each `--pattern` name may be given once. A failed journalctl, or a `--follow` journal stream that ends, exits 2. |
| [`strace-summary.sh`](strace-summary.sh) | Wrap `strace -c -f` and emit top-N syscalls by time and by count, plus a JSON-report. Its options, the universal ones included, go before the traced command: `strace-summary.sh sort -n FILE` traces `sort -n FILE`. The raw strace output is kept only with `--raw FILE`. Linux only. |
| [`gdb-attach.sh`](gdb-attach.sh) | Safely attach gdb to a running PID, dump backtraces of every thread to `--output FILE` (default `gdb-attach-PID.txt` in the current directory), optionally generate a core with `--core`, then detach. Times out on hangs; gdb printing no thread or no frame is exit 2. The "what's this stuck process doing?" forensic. |

Every script supports `--help`, `--version`, `--dry-run`,
`--json-report=PATH`, `--log-level=LEVEL`. See
[`docs/style.md`](../../docs/style.md#universal-cli-flags) for the
contract. They are read anywhere before `--`, except in
`strace-summary.sh`, whose operands are the command it traces: there they
are read only before that command, after which every word is the
command's own, as with `strace`, `env` and `time`. Neither `strace-summary.sh` nor `gdb-attach.sh`
writes anything but its log to the log directory: their outputs go
where `--raw`, `--output` and `--core` say.

## What this category does not cover

The scripts here do not wrap `rr`, `bpftrace`, `valgrind`, `heaptrack`,
`lldb` or `perf`:

- They need root or kernel-level setup that breaks CI portability.
- They produce binary artifacts (rr traces, perf profiles, heaptrack
  recordings) that this category has no viewer for.
- Most operators don't *have* them installed by default; the
  wrappers would be ones nobody can run.

For `perf`, the performance category's
[`flamegraph-from-perf.sh`](../performance/flamegraph-from-perf.sh)
records a profile and renders it as a flamegraph.

The four shipped here need only Python or a widely packaged tool
(`strace`, `gdb`, `journalctl`), are cheap to wrap, and answer the
most common "what's wrong" questions.

## Recommended adoption sequence

1. **First: `dep-checker.py` in your deploy pipeline.** A 5-line
   `deps.toml` catches "the new sysadmin upgraded the host, now the
   binary won't start" before the deploy ships.
2. **Next: `log-anomaly-watcher.py` as a systemd unit.** Pick three
   patterns ("OOM", "SIGSEGV", "panic") with threshold 1 each. Wire
   the JSON line output into your existing alerting.
3. **First incident: `strace-summary.sh` for "why is startup slow"**
   or **`gdb-attach.sh` for "why is this process pegged at 100 %
   CPU?"** Keep the backtrace report: it'll be the start of every
   future post-mortem in this codebase.

## Decision: which other tools to add

[`decision-matrix.md`](decision-matrix.md) compares the broader
debugging ecosystem (`strace` / `gdb` / `rr` / `bpftrace` / `perf` /
`valgrind` / `heaptrack` / `lldb`) so you can decide which to install
on top of the shipped four.

## Recipes

- [`recipes/stuck-process.md`](recipes/stuck-process.md): diagnose a
  100 %-CPU process step by step with `strace-summary.sh` and
  `gdb-attach.sh`.
- [`recipes/startup-perf.md`](recipes/startup-perf.md): explain why
  a binary takes seconds to start (`utilifex-development-strace-summary -- ./binary`,
  read the top-by-time table, fix what's actually slow).
- [`recipes/prod-debug-without-root.md`](recipes/prod-debug-without-root.md):
  what you *can* do when ptrace is locked down by sysctl.

## Compatibility notes

- `strace-summary.sh` and `gdb-attach.sh` are Linux only (strace and
  ptrace are Linux features; `dtrace` is a separate ecosystem on
  macOS/BSDs and is not wrapped here).
- `log-anomaly-watcher.py`'s `--journalctl` mode requires
  `journalctl` (Linux + systemd). The `--file` mode works anywhere.
- `dep-checker.py` is fully cross-platform.

## Sources

- [Brendan Gregg: Linux Performance](https://www.brendangregg.com/linuxperf.html)
- [strace manpage](https://www.man7.org/linux/man-pages/man1/strace.1.html)
- [gdb manpage](https://sourceware.org/gdb/onlinedocs/gdb/)
- [Linux Journal: Debugging with GDB and strace](https://www.linuxjournal.com/content/debugging-and-profiling-linux-applications-gdb-and-strace)
- [The Art of Machinery: strace for deployment debugging](https://theartofmachinery.com/2019/11/14/deployment_debugging_strace.html)
